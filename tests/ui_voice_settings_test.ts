import { unlockVault, lockVaultFully } from './helpers/vaultEndpointHarness.ts';
import { after, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { JSDOM } from 'jsdom';
import { createElement as h, act } from 'react';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import type { VoiceSpeakerLock } from '../src/ui/api/voice.ts';
import { SPEAKER_DIM, SPEAKER_MODEL } from '../src/ui/services/voice/speakerModelConfig.ts';
import { voiceFixtureBoot, voiceFixtureBridge, voiceFixtureProfile, voiceFixtureProviders, voiceSettingsFixture } from './helpers/voiceSettingsFixture.ts';

const dom = new JSDOM('<!doctype html><html><body></body></html>', { url: 'https://fixture.test/' });
const actualFetch = globalThis.fetch;
Object.assign(globalThis, { window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, IS_REACT_ACT_ENVIRONMENT: true });
Object.defineProperty(dom.window, 'matchMedia', { value: () => ({
  matches: false, addEventListener() {}, removeEventListener() {},
}) });
dom.window.HTMLElement.prototype.scrollIntoView = () => {};
Object.assign(globalThis, { CSS: { escape: (id: string) => id.replace(/[^\w-]/g, char => '\\' + char) } });
after(() => dom.window.close());

const { createRoot } = await import('react-dom/client');
const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
const { default: vault } = await import('../src/ui/store/vaultSlice.ts');
const { useVoiceCallProfile } = await import('../src/ui/api/endpoints/voiceCall.ts');
const { VoiceSettings } = await import('../src/ui/components/settings/VoiceSettings.tsx');
const { setExpectedUserId } = await import('../src/ui/utils/expectedUser.ts');
const { decryptVaultCommand } = await import('../src/ui/utils/vaultCrypto.ts');
const sample = new Uint8Array(readFileSync(new URL('../src/ui/components/settings/voice/voice-test-sample.ogg', import.meta.url)));

function CallProfileProbe() {
  const result = useVoiceCallProfile();
  return h('output', { 'data-debug-id': 'fixture-cached-call-policy' }, result.currentData?.interrupt_policy);
}

async function setup(t: import('node:test').TestContext, seed = false, probeCall = false, legacyQueue = false, speakerLock?: VoiceSpeakerLock) {
  const fixture = voiceSettingsFixture({ sample, ...(seed ? {
    seed: voiceFixtureProviders,
    initialProfile: { ...voiceFixtureProfile, interrupt_policy: legacyQueue ? 'queue' : 'cancel', speaker_lock: speakerLock },
  } : {}) });
  const store = configureStore({
    reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer, vault },
    middleware: defaults => defaults().concat(heimdallApi.middleware),
    // Feed this isolated JSDOM renderer subscription changes without RTK's browser animation-frame batching.
    enhancers: defaults => defaults({ autoBatch: false }),
  });
  const keyring = await unlockVault(store, 'ab'.repeat(32));
  globalThis.fetch = fixture.fetchMock;
  const rootEl = document.createElement('div');
  document.body.append(rootEl);
  const root = createRoot(rootEl);
  t.after(async () => {
    await act(async () => { root.unmount(); await lockVaultFully(store); });
    rootEl.remove();
    globalThis.fetch = actualFetch;
  });
  await act(async () => root.render(h(Provider, { store, children: h('div', null,
    h(VoiceSettings), probeCall ? h(CallProfileProbe) : null) })));

  function control<T extends HTMLElement = HTMLInputElement>(id: string) {
    const node = rootEl.querySelector<T>(`[data-debug-id="${id}"]`);
    assert.ok(node, 'missing control ' + id);
    return node;
  }
  const click = (id: string, afterClick?: Promise<void>) => act(async () => { control(id).click(); await afterClick; });
  const fill = async (id: string, value: string) => {
    const node = control(id);
    if (node.getAttribute('role') === 'combobox') {
      // DS Select: open it, then pick the option with that value.
      await act(async () => node.click());
      const option = Array.from(document.querySelectorAll<HTMLElement>('[role="option"]')).find(item => item.dataset.value === value);
      assert.ok(option, `missing option ${value} for ${id}`);
      await act(async () => option.click());
      return;
    }
    await act(async () => {
      const proto = node.tagName === 'TEXTAREA' ? dom.window.HTMLTextAreaElement.prototype : dom.window.HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(proto, 'value')!.set!.call(node, value);
      node.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
    });
  };
  const content = (id: string) => control<HTMLElement>(id).textContent ?? '';
  const expectSave = (method: string, path: string) => {
    const request = fixture.requests.findLast(item => item.method === method && item.path === '/api/v1' + path);
    assert.ok(request, method + ' ' + path + ' did not run. ' + rootEl.textContent);
    return JSON.parse(request.body);
  };
  async function choose(id: string, label: string) {
    await click(id);
    const option = Array.from(document.querySelectorAll<HTMLElement>('[role="option"]')).find(item => item.textContent === label);
    assert.ok(option, 'missing option ' + label);
    await act(async () => option.click());
  }
  /** A DS Select's options (opens and closes it): value, text and whether it is the selected one. */
  async function options(id: string) {
    await click(id);
    const list = Array.from(document.querySelectorAll<HTMLElement>('[role="option"]')).map(item => ({
      value: item.dataset.value ?? '', text: item.textContent ?? '', selected: item.getAttribute('aria-selected') === 'true',
    }));
    await click(id);
    return list;
  }
  // The DS Select trigger mirrors its value in data-value (also when disabled).
  const selected = async (id: string) => control<HTMLElement>(id).dataset.value ?? '';
  return { ...fixture, keyring, control, click, fill, content, expectSave, choose, options, selected };
}

const uiTest = (name: string, run: (t: import('node:test').TestContext) => Promise<void>) => test(name, { timeout: 5000 }, run);

uiTest('the voice debug toggle persists for this account without modifying its call profile', async t => {
  setExpectedUserId('usr_voice_debug_fixture');
  const previous = Object.getOwnPropertyDescriptor(globalThis, 'localStorage');
  Object.defineProperty(globalThis, 'localStorage', { configurable: true, value: dom.window.localStorage });
  t.after(() => {
    dom.window.localStorage.clear();
    setExpectedUserId('');
    if (previous) Object.defineProperty(globalThis, 'localStorage', previous);
    else Reflect.deleteProperty(globalThis, 'localStorage');
  });
  const ui = await setup(t);
  const toggle = ui.control('voice-debug-toggle');
  assert.equal(toggle.getAttribute('aria-checked'), 'false');
  await ui.click('voice-debug-toggle');
  assert.equal(toggle.getAttribute('aria-checked'), 'true');
  assert.equal(dom.window.localStorage.getItem('heimdall-voice-debug-report:usr_voice_debug_fixture'), '1');
  assert.equal(ui.requests.some(item => item.method !== 'GET'), false);
});

uiTest('create and edit a Ninjy app without losing its environment or using a TCP service', async t => {
  const ui = await setup(t);
  await ui.click('voice-provider-add');
  await ui.fill('voice-provider-name', 'Speech on an app');
  await ui.fill('voice-location-app', 'app_speech');
  await ui.fill('voice-location-environment', 'dev');
  assert.equal((await ui.options('voice-location-service')).some(item => /not-http/.test(item.text)), false);
  await ui.fill('voice-location-service', 'speech-dev');
  await ui.click('voice-provider-save');
  assert.deepEqual(ui.expectSave('POST', '/voice/providers').location, { kind: 'app', app_id: 'app_speech', env: 'dev', service: 'speech-dev' });
  await ui.click('voice-provider-edit-vp_added_1');
  assert.equal(await ui.selected('voice-location-service'), 'speech-dev');
  await ui.fill('voice-location-environment', 'prod');
  assert.equal(await ui.selected('voice-location-service'), '');
  assert.equal((await ui.options('voice-location-service')).some(item => /speech-dev/.test(item.text)), false);
  await ui.fill('voice-location-service', 'speech');
  await ui.click('voice-provider-save');
  assert.deepEqual(ui.expectSave('PUT', '/voice/providers/vp_added_1').location, { kind: 'app', app_id: 'app_speech', env: 'prod', service: 'speech' });
});

uiTest('bind draft app credentials to the resolved app run without saving', async t => {
  const ui = await setup(t);
  await ui.click('voice-provider-add');
  await ui.fill('voice-location-app', 'app_speech');
  await ui.fill('voice-location-service', 'speech');
  await ui.fill('voice-provider-auth-style', 'bearer');
  await ui.fill('voice-provider-api-key', 'fixture-app-key');

  await act(async () => ui.whenRequest('POST', '/api/v1/voice/discovery'));
  const draft = ui.expectSave('POST', '/voice/discovery');
  assert.equal(ui.requests.some(r => r.path === '/api/v1/voice/providers' && r.method === 'POST'), false);
  const operation = JSON.parse(await decryptVaultCommand(draft.sealed, ui.keyring));
  const binding = 'apprun_fixture\n3\n' + draft.config_json;
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(binding));
  assert.equal(operation.version, Buffer.from(digest).toString('hex'));
  assert.equal(operation.body.api_key, 'fixture-app-key');
});

uiTest('discover draft TTS choices without saving, select a model and voice, and keep a custom voice on edit', async t => {
  const ui = await setup(t);
  await ui.click('voice-provider-add');
  await ui.fill('voice-provider-name', 'Bridge speech');
  await ui.fill('voice-provider-kind', 'tts');
  await ui.click('voice-location-kind-bridge');
  await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
  await ui.fill('voice-location-port', '8770');
  assert.match(ui.content('voice-provider-warnings'), /Plain HTTP/);
  await act(async () => ui.whenRequest('POST', '/api/v1/voice/discovery'));
  assert.equal(ui.expectSave('POST', '/voice/discovery').provider_id, undefined);
  assert.equal(ui.requests.filter(r => r.path === '/api/v1/voice/providers' && r.method === 'POST').length, 0);
  await ui.choose('voice-provider-model-select', 'fixture-kokoro');
  await ui.choose('voice-provider-voice-select', 'hf_alpha');
  await ui.click('voice-provider-save');
  assert.deepEqual(ui.expectSave('POST', '/voice/providers').location, { kind: 'bridge', bridge_id: voiceFixtureBridge, host: '127.0.0.1', scheme: 'http', port: 8770 });
  await ui.click('voice-provider-edit-vp_added_1');
  assert.equal(ui.control('voice-location-port').value, '8770');
  await act(async () => ui.whenRequest('POST', '/api/v1/voice/discovery', 2));
  await ui.choose('voice-provider-voice-select', 'Custom');
  await ui.fill('voice-provider-voice', 'a-manual-voice');
  await ui.fill('voice-location-host', 'speech.lan');
  await ui.fill('voice-location-scheme', 'https');
  await ui.click('voice-provider-tls-verify');
  assert.match(ui.content('voice-provider-warnings'), /TLS verification is off/);
  ui.failNextDiscovery();
  await act(async () => ui.whenRequest('POST', '/api/v1/voice/discovery', 3));
  const draft = ui.expectSave('POST', '/voice/discovery');
  assert.equal(draft.provider_id, 'vp_added_1');
  assert.equal(JSON.parse(draft.config_json).location.host, 'speech.lan');
  assert.match(ui.content('voice-provider-editor'), /Couldn’t load choices/);
  assert.equal(ui.control('voice-provider-voice').value, 'a-manual-voice');
  await ui.click('voice-model-discover');
  await act(async () => ui.whenRequest('POST', '/api/v1/voice/discovery', 4));
  assert.doesNotMatch(ui.content('voice-provider-editor'), /Couldn’t load choices/);
  await ui.click('voice-provider-save');
  const body = ui.expectSave('PUT', '/voice/providers/vp_added_1');
  assert.equal(body.voice, 'a-manual-voice');
  assert.equal(body.location.host, 'speech.lan');
  assert.equal(body.location.scheme, 'https');
  assert.equal(body.tls_verify, false);
});

uiTest('create and edit a custom URL with ciphertext-only credentials, preserving the binding on a normal edit', async t => {
  const ui = await setup(t);
  const secret = 'fixture-header-value-not-for-the-hub';
  const key = 'fixture-api-key-not-for-the-hub';
  await ui.click('voice-provider-add');
  await ui.fill('voice-provider-name', 'Custom speech');
  await ui.click('voice-location-kind-url');
  await ui.fill('voice-location-url', 'https://voice.example.test');
  await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
  await ui.fill('voice-provider-auth-style', 'bearer');
  await ui.fill('voice-provider-api-key', key);
  await ui.click('voice-header-add');
  await ui.fill('voice-header-0-name', 'X-Speech-Token');
  await ui.click('voice-header-0-secret');
  assert.equal(ui.control('voice-header-0-value').type, 'password');
  await ui.fill('voice-header-0-value', secret);
  await ui.click('voice-header-add');
  await ui.fill('voice-header-1-name', 'X-Region');
  await ui.fill('voice-header-1-value', 'local');
  await act(async () => ui.whenRequest('POST', '/api/v1/voice/discovery'));
  const draft = ui.expectSave('POST', '/voice/discovery');
  assert.ok(!JSON.stringify(draft).includes(key) && !JSON.stringify(draft).includes(secret));
  assert.equal(ui.requests.filter(r => r.path === '/api/v1/voice/providers' && r.method === 'POST').length, 0);
  const probe = JSON.parse(await decryptVaultCommand(draft.sealed, ui.keyring));
  assert.equal(probe.provider_id, 'voice_discovery');
  assert.equal(probe.bridge_id, voiceFixtureBridge);
  assert.equal(probe.boot_id, voiceFixtureBoot);
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode('\n0\n' + draft.config_json));
  assert.equal(probe.version, Buffer.from(digest).toString('hex'));
  assert.deepEqual(probe.body, { api_key: key, secret_headers: [{ name: 'X-Speech-Token', value: secret }] });

  await ui.click('voice-provider-save', ui.whenRequest('PUT', '/api/v1/voice/providers/vp_added_1/secrets'));
  const body = ui.expectSave('POST', '/voice/providers');
  assert.deepEqual(body.location, { kind: 'url', url: 'https://voice.example.test', run_from_bridge_id: voiceFixtureBridge, allow_plain_http: false });
  assert.deepEqual(body.headers, [
    { name: 'X-Speech-Token', value: '', secret: true }, { name: 'X-Region', value: 'local', secret: false },
  ]);
  const sealed = ui.expectSave('PUT', '/voice/providers/vp_added_1/secrets');
  assert.deepEqual(Object.keys(sealed).sort(), ['bridge_id', 'connection_revision', 'sealed', 'version']);
  assert.match(sealed.sealed, /^vault:v2:/);
  const operation = JSON.parse(await decryptVaultCommand(sealed.sealed, ui.keyring));
  assert.equal(operation.provider_id, 'vp_added_1');
  assert.equal(operation.bridge_id, voiceFixtureBridge);
  assert.equal(operation.boot_id, voiceFixtureBoot);
  assert.equal(operation.version, sealed.version);
  assert.deepEqual(operation.body, { api_key: key, secret_headers: [{ name: 'X-Speech-Token', value: secret }] });

  await ui.click('voice-provider-edit-vp_added_1');
  assert.equal(ui.control('voice-provider-api-key').value, '');
  assert.equal(ui.control('voice-header-0-value').disabled, true);
  await ui.fill('voice-provider-name', 'Custom speech renamed');
  await ui.click('voice-provider-save');
  assert.equal(ui.expectSave('PUT', '/voice/providers/vp_added_1').name, 'Custom speech renamed');
  assert.equal(ui.requests.filter(request => request.method === 'PUT' && request.path.endsWith('/secrets')).length, 1);
  assert.ok(ui.requests.every(request => !request.body.includes(secret) && !request.body.includes(key)), 'a secret appeared in a Hub request');
});

uiTest('reject pasted URL credentials before any provider write', async t => {
  const ui = await setup(t);
  await ui.click('voice-provider-add');
  await ui.fill('voice-provider-name', 'Custom speech');
  await ui.click('voice-location-kind-url');
  await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
  for (const url of [
    'https://user:fixture-password@voice.example.test',
    'https://voice.example.test/v1?api_key=fixture-query-value',
  ]) {
    await ui.fill('voice-location-url', url);
    await ui.click('voice-provider-save');
    assert.match(ui.content('voice-provider-editor'), /sealed authentication/);
    assert.equal(ui.requests.filter(request => request.method !== 'GET' && request.path.includes('/voice/providers')).length, 0);
  }
});

uiTest('credential retry reuses the saved provider ID and unmarking a secret discards its value', async t => {
  const ui = await setup(t);
  await ui.click('voice-provider-add');
  await ui.fill('voice-provider-name', 'Retry credentials');
  await ui.click('voice-location-kind-bridge');
  await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
  await ui.fill('voice-location-port', '8770');
  await ui.click('voice-header-add');
  await ui.fill('voice-header-0-name', 'X-Internal');
  await ui.click('voice-header-0-secret');
  await ui.fill('voice-header-0-value', 'discard-me');
  await ui.click('voice-header-0-secret');
  assert.equal(ui.control('voice-header-0-value').value, '');
  await ui.click('voice-header-0-secret');
  await ui.fill('voice-header-0-value', 'sealed-on-retry');
  ui.failNextSecret();
  await ui.click('voice-provider-save', ui.whenRequest('PUT', '/api/v1/voice/providers/vp_added_1/secrets'));
  assert.match(ui.content('voice-provider-editor'), /Configuration was saved, but credentials were not stored/);
  const confirmDiscard = t.mock.method(dom.window, 'confirm', (_message?: string) => false);
  const dismissLabel = ui.content('voice-provider-editor-close');
  await ui.click('voice-provider-editor-close');
  assert.equal(confirmDiscard.mock.callCount(), 1);
  assert.match(String(confirmDiscard.mock.calls[0].arguments[0]), /Discard unsaved voice provider changes/);
  assert.equal(dismissLabel, 'Cancel');
  assert.equal(ui.control('voice-header-0-value').value, 'sealed-on-retry');

  await ui.click('voice-provider-save', ui.whenRequest('PUT', '/api/v1/voice/providers/vp_added_1/secrets', 2));
  assert.match(ui.content('voice-provider-save-status'), /Provider saved/);
  assert.equal(ui.requests.filter(request => request.method === 'POST' && request.path === '/api/v1/voice/providers').length, 1);
  const writes = ui.requests.filter(request => request.method === 'PUT' && request.path.endsWith('/secrets')).map(request => JSON.parse(request.body));
  assert.equal(writes.length, 2);
  assert.notEqual(writes[0].version, writes[1].version);
  assert.deepEqual(JSON.parse(await decryptVaultCommand(writes[1].sealed, ui.keyring)).body.secret_headers,
    [{ name: 'X-Internal', value: 'sealed-on-retry' }]);
  assert.ok(ui.requests.every(request => !request.body.includes('discard-me') && !request.body.includes('sealed-on-retry')));
});

uiTest('fence the old same-bridge credentials after an endpoint edit and a failed replacement', async t => {
  const ui = await setup(t, true);
  // Use the actual initial UI/API to configure a binding before changing the endpoint.
  await ui.click('voice-provider-edit-vp_custom');
  await ui.fill('voice-provider-auth-style', 'bearer');
  await ui.fill('voice-provider-api-key', 'old-fixture-key');
  const secretPath = '/api/v1/voice/providers/vp_custom/secrets';
  await ui.click('voice-provider-save', ui.whenRequest('PUT', secretPath));

  await ui.click('voice-provider-edit-vp_custom');
  await ui.fill('voice-location-url', 'http://new-voice.example.test:8080');
  assert.match(ui.content('voice-provider-warnings'), /Plain HTTP/);
  await ui.click('voice-location-allow-http');
  await ui.click('voice-provider-replace-credentials');
  await ui.fill('voice-provider-api-key', 'replacement-fixture-key');
  ui.failNextSecret();
  await ui.click('voice-provider-save', ui.whenRequest('PUT', secretPath, 2));
  assert.match(ui.content('voice-provider-editor'), /Configuration was saved, but credentials were not stored/);
  assert.match(ui.content('voice-provider-row-vp_custom'), /Credentials need replacement/);
  assert.equal(ui.expectSave('PUT', '/voice/providers/vp_custom').location.allow_plain_http, true);
  await ui.fill('voice-test-connection-provider', 'vp_custom');
  await ui.click('voice-test-health');
  assert.match(ui.content('voice-test-panel'), /re-enter voice credentials/);

  await ui.click('voice-provider-save', ui.whenRequest('PUT', secretPath, 3));
  assert.match(ui.content('voice-provider-save-status'), /Provider saved/);
  assert.doesNotMatch(ui.content('voice-provider-row-vp_custom'), /Credentials need replacement/);
  const writes = ui.requests.filter(request => request.method === 'PUT' && request.path === secretPath).map(request => JSON.parse(request.body));
  assert.notEqual(writes[0].connection_revision, writes[1].connection_revision);
  assert.equal(writes[1].connection_revision, writes[2].connection_revision);
  assert.notEqual(writes[1].version, writes[2].version);
  assert.equal(ui.requests.filter(request => request.method === 'PUT' && request.path === '/api/v1/voice/providers/vp_custom').length, 2);
  assert.ok(ui.requests.every(request => !request.body.includes('old-fixture-key') && !request.body.includes('replacement-fixture-key')));
});

uiTest('run connection, STT, TTS, and a two-provider round trip against the test API', async t => {
  const ui = await setup(t, true);
  await ui.click('voice-test-health');
  assert.match(ui.content('voice-test-panel'), /Connection passed in 27 ms/);
  await ui.click('voice-test-stt');
  assert.match(ui.content('voice-test-transcript'), /Heimdall test transcript/);
  assert.deepEqual(Buffer.from(ui.expectSave('POST', '/voice/providers/vp_stt/test').audio_b64, 'base64'), Buffer.from(sample));
  await ui.fill('voice-test-text', 'Say this instead');
  await ui.click('voice-test-tts');
  assert.deepEqual(ui.expectSave('POST', '/voice/providers/vp_tts/test'), { op: 'tts', text: 'Say this instead' });
  assert.match(ui.control<HTMLAudioElement>('voice-test-audio').src, /^blob:/);
  const checkpoint = ui.requests.length;
  await ui.click('voice-test-roundtrip');
  const calls = ui.requests.slice(checkpoint).filter(request => request.path.endsWith('/test'));
  assert.deepEqual(calls.map(request => [request.path, JSON.parse(request.body).op]), [
    ['/api/v1/voice/providers/vp_stt/test', 'stt'], ['/api/v1/voice/providers/vp_tts/test', 'tts'],
  ]);
  assert.equal(JSON.parse(calls[1].body).text, 'Heimdall test transcript');
  assert.match(ui.content('voice-test-panel'), /Round trip passed/);
  ui.failNextTest();
  await ui.click('voice-test-health');
  assert.match(ui.content('voice-test-panel'), /provider returned an HTTP error/i);
  assert.match(ui.content('voice-provider-row-vp_stt'), /Last test failed/);
});

uiTest('shows sanitized ElevenLabs diagnostics for a failed TTS test', async t => {
  const ui = await setup(t, true);
  ui.failNextTest('voice_elevenlabs_provider_error: voice_not_found - Choose another voice.');
  await ui.click('voice-test-tts');
  assert.match(ui.content('voice-test-panel'), /ElevenLabs could not generate speech[.] voice_not_found - Choose another voice[.]/);
});

uiTest('save profile changes without an option to queue call interruptions', async t => {
  const ui = await setup(t, true, true, true);
  assert.equal(ui.content('fixture-cached-call-policy'), 'queue');
  await ui.click('voice-profile-enable');
  await ui.fill('voice-profile-language-mode', 'pinned');
  await ui.fill('voice-profile-language', 'hi');
  await ui.fill('voice-profile-voice-id-0', 'hf_beta');
  await ui.click('voice-profile-timing-summary');
  await ui.fill('voice-profile-vad-silence', '750');
  await ui.fill('voice-profile-vad-barge-in', '1800');
  assert.doesNotMatch(ui.content('voice-profile'), /queue my speech|when i speak during a reply/i);
  await ui.fill('voice-profile-auto-hangup', '15');
  await ui.click('voice-profile-save', ui.whenRequest('GET', '/api/v1/voice/profile', 3));
  const saved = ui.expectSave('PUT', '/voice/profile');
  assert.equal(saved.enabled, false);
  assert.equal(saved.language, 'hi');
  assert.deepEqual(saved.voice_by_language, { hi: 'hf_beta' });
  assert.equal(saved.vad.silence_ms, 750);
  assert.equal(saved.vad.barge_in_ms, 1800);
  assert.equal(saved.interrupt_policy, 'cancel');
  assert.equal(ui.content('fixture-cached-call-policy'), 'cancel');
  assert.equal(saved.auto_hangup_min, 15);
});

uiTest('preserve an enrolled speaker lock when saving an unrelated voice setting', async t => {
  const speakerLock: VoiceSpeakerLock = {
    enabled: true, threshold: 0.72, model: SPEAKER_MODEL, dim: SPEAKER_DIM,
    embedding: [1, ...Array(SPEAKER_DIM - 1).fill(0)], seconds: 29, enrolled_at: '2026-12-04T07:00:00Z',
  };
  const ui = await setup(t, true, false, false, speakerLock);
  await ui.click('voice-profile-timing-summary');
  await ui.fill('voice-profile-auto-hangup', '15');
  await ui.click('voice-profile-save');
  const saved = ui.expectSave('PUT', '/voice/profile');
  assert.equal(saved.auto_hangup_min, 15);
  assert.deepEqual(saved.speaker_lock, speakerLock);
});

uiTest('an unenrolled profile cannot enable speaker lock but can save an advanced threshold', async t => {
  const ui = await setup(t);
  const toggle = ui.control<HTMLButtonElement>('speaker-lock-toggle');
  assert.equal(toggle.getAttribute('aria-checked'), 'false');
  assert.equal(toggle.disabled, true);
  assert.match(ui.content('speaker-lock-status'), /Not enrolled/);
  await ui.click('speaker-lock-enroll');
  assert.match(ui.content('speaker-lock-recorder'), /4, 7, 12, 25, 38/);
  await ui.click('speaker-lock-advanced');
  assert.equal(ui.control('speaker-lock-threshold').value, '0.65');
  await ui.fill('speaker-lock-threshold', '0.71');
  await ui.click('voice-profile-save');
  assert.deepEqual(ui.expectSave('PUT', '/voice/profile').speaker_lock, { enabled: false, threshold: 0.71 });
});

uiTest('delete enrollment disables the lock and saves no embedding or enrollment metadata', async t => {
  const ui = await setup(t, true, false, false, {
    enabled: true, threshold: 0.72, model: SPEAKER_MODEL, dim: SPEAKER_DIM,
    embedding: [1, ...Array(SPEAKER_DIM - 1).fill(0)], seconds: 29, enrolled_at: '2026-12-04T07:00:00Z',
  });
  const toggle = ui.control<HTMLButtonElement>('speaker-lock-toggle');
  assert.equal(toggle.disabled, false);
  assert.match(ui.content('speaker-lock-status'), /Enrolled on.*\(29 s\)/);
  await ui.click('speaker-lock-delete');
  assert.equal(toggle.disabled, true);
  assert.equal(toggle.getAttribute('aria-checked'), 'false');
  await ui.click('voice-profile-save');
  assert.deepEqual(ui.expectSave('PUT', '/voice/profile').speaker_lock, { enabled: false, threshold: 0.72 });
});

uiTest('configure ElevenLabs Scribe with a batch model and a sealed key', async t => {
  const ui = await setup(t);
  const key = 'fixture-scribe-key-only';
  await ui.click('voice-provider-add');
  await ui.fill('voice-provider-name', 'ElevenLabs transcription');
  assert.ok((await ui.options('voice-provider-protocol')).some(item => /ElevenLabs speech-to-text/.test(item.text)));
  await ui.fill('voice-provider-protocol', 'elevenlabs-speech-to-text');
  assert.equal(await ui.selected('voice-provider-auth-style'), 'header');
  assert.equal(ui.control('voice-provider-auth-name').value, 'xi-api-key');
  assert.equal(ui.control('voice-provider-model').value, 'scribe_v2');
  assert.equal(ui.control('voice-provider-base-path').value, '/v1');
  assert.equal(ui.control('voice-location-url').value, 'https://api.elevenlabs.io');
  await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
  await ui.fill('voice-provider-api-key', key);
  await ui.click('voice-provider-save', ui.whenRequest('PUT', '/api/v1/voice/providers/vp_added_1/secrets'));
  const saved = ui.expectSave('POST', '/voice/providers');
  assert.equal(saved.kind, 'stt');
  assert.equal(saved.protocol, 'elevenlabs-speech-to-text');
  assert.equal(saved.model, 'scribe_v2');
  assert.equal(saved.auth_name, 'xi-api-key');
  const binding = ui.expectSave('PUT', '/voice/providers/vp_added_1/secrets');
  assert.equal(JSON.parse(await decryptVaultCommand(binding.sealed, ui.keyring)).body.api_key, key);
  assert.ok(ui.requests.every(request => !request.body.includes(key)));
});

uiTest('configure ElevenLabs with sealed key and the selected voice for speech tests', async t => {
  const ui = await setup(t);
  const key = 'fixture-eleven-key-only';
  await ui.click('voice-provider-add');
  await ui.fill('voice-provider-name', 'ElevenLabs voice');
  await ui.fill('voice-provider-kind', 'tts');
  const protocols = (await ui.options('voice-provider-protocol')).map(item => item.text).join('\n');
  assert.match(protocols, /ElevenLabs streaming/);
  assert.doesNotMatch(protocols, /not available/);
  await ui.fill('voice-provider-protocol', 'elevenlabs-stream-input');
  assert.equal(await ui.selected('voice-provider-auth-style'), 'header');
  assert.equal(ui.control('voice-provider-auth-name').value, 'xi-api-key');
  assert.equal(ui.control('voice-location-url').value, 'https://api.elevenlabs.io');
  await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
  await ui.fill('voice-provider-model', 'fixture-eleven-model');
  await ui.fill('voice-provider-voice', 'fixture-voice-id');
  await ui.fill('voice-provider-api-key', key);
  await ui.click('voice-provider-save', ui.whenRequest('PUT', '/api/v1/voice/providers/vp_added_1/secrets'));
  const saved = ui.expectSave('POST', '/voice/providers');
  assert.equal(saved.protocol, 'elevenlabs-stream-input');
  assert.equal(saved.model, 'fixture-eleven-model');
  assert.equal(saved.voice, 'fixture-voice-id');
  assert.equal(saved.auth_name, 'xi-api-key');
  const binding = ui.expectSave('PUT', '/voice/providers/vp_added_1/secrets');
  assert.equal(JSON.parse(await decryptVaultCommand(binding.sealed, ui.keyring)).body.api_key, key);
  assert.ok(ui.requests.every(request => !request.body.includes(key)));
});

uiTest('save ElevenLabs credentials with no model or voice ID and return to the list', async t => {
  const ui = await setup(t);
  const key = 'fixture-eleven-no-voice-key';
  await ui.click('voice-provider-add');
  await ui.fill('voice-provider-name', 'ElevenLabs defaults');
  await ui.fill('voice-provider-kind', 'tts');
  await ui.fill('voice-provider-protocol', 'elevenlabs-stream-input');
  await ui.fill('voice-provider-api-key', key);
  await ui.click('voice-provider-save');
  assert.match(ui.content('voice-provider-editor'), /Run from bridge/);
  assert.equal(ui.requests.filter(r => r.method === 'POST' && r.path === '/api/v1/voice/providers').length, 0);
  await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
  assert.equal(ui.control('voice-provider-model').value, '');
  assert.equal(ui.control('voice-provider-voice').value, '');
  const form = ui.control<HTMLFormElement>('voice-provider-form');
  assert.equal(form.checkValidity(), true, 'blank model and voice must not block native form submission');
  const receipt = Promise.withResolvers<void>();
  ui.pauseNextSecretUntil(receipt.promise);
  try {
    await ui.click('voice-provider-save', ui.whenRequest('PUT', '/api/v1/voice/providers/vp_added_1/secrets'));
    assert.match(ui.content('voice-provider-save'), /Saving provider/);
    assert.equal(ui.control<HTMLButtonElement>('voice-provider-editor-close').disabled, true);
    assert.equal(ui.content('voice-provider-save-status'), '');
  } finally {
    await act(async () => receipt.resolve());
  }
  const saved = ui.expectSave('POST', '/voice/providers');
  assert.equal(saved.model, '');
  assert.equal(saved.voice, '');
  const binding = ui.expectSave('PUT', '/voice/providers/vp_added_1/secrets');
  assert.equal(JSON.parse(await decryptVaultCommand(binding.sealed, ui.keyring)).body.api_key, key);
  assert.match(ui.content('voice-provider-row-vp_added_1'), /ElevenLabs defaults/);
  assert.match(ui.content('voice-provider-save-status'), /Provider saved/);
  assert.equal(document.activeElement, ui.control('voice-provider-save-status'));
  assert.equal(document.querySelector('[data-debug-id="voice-provider-editor"]'), null);
  const persisted = await ui.fetchMock('/api/v1/voice/providers').then(res => res.json());
  assert.equal(persisted.data.providers[0].secret_version, binding.version);
});

for (const change of [
  { from: 'deepgram-live', to: 'elevenlabs-realtime-stt', url: 'https://api.elevenlabs.io', authStyle: 'header', authName: 'xi-api-key' },
  { from: 'elevenlabs-realtime-stt', to: 'deepgram-live', url: 'https://api.deepgram.com', authStyle: 'token', authName: '' },
  { from: 'deepgram-live', to: 'elevenlabs-realtime-stt', url: 'https://custom.example.test/stt', authStyle: 'header',
    authName: 'xi-api-key', custom: true },
]) {
  uiTest(`switching from ${change.from} to ${change.to} saves a safe host and auth pairing${change.custom ? ' with a custom location' : ''}`, async t => {
    const ui = await setup(t);
    const key = 'fixture-switched-live-key';
    await ui.click('voice-provider-add');
    await ui.fill('voice-provider-name', 'Switched live transcription');
    await ui.fill('voice-provider-protocol', change.from);
    await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
    if (change.custom) await ui.fill('voice-location-url', change.url);
    await ui.fill('voice-provider-api-key', 'fixture-previous-vendor-key');
    await ui.fill('voice-provider-protocol', change.to);
    assert.equal(ui.control('voice-provider-api-key').value, '');
    await ui.fill('voice-provider-api-key', key);
    await ui.click('voice-provider-save', ui.whenRequest('PUT', '/api/v1/voice/providers/vp_added_1/secrets'));
    const saved = ui.expectSave('POST', '/voice/providers');
    assert.equal(saved.protocol, change.to);
    assert.equal(saved.location.url, change.url);
    assert.equal(saved.location.run_from_bridge_id, voiceFixtureBridge);
    assert.equal(saved.auth_style, change.authStyle);
    assert.equal(saved.auth_name, change.authName);
    assert.equal(saved.model, change.to === 'elevenlabs-realtime-stt' ? 'scribe_v2_realtime' : '');
    const binding = ui.expectSave('PUT', '/voice/providers/vp_added_1/secrets');
    assert.equal(JSON.parse(await decryptVaultCommand(binding.sealed, ui.keyring)).body.api_key, key);
    assert.ok(ui.requests.every(request => !request.body.includes(key)));
  });
}

for (const replacing of [false, true]) {
  uiTest(`switching vendor draft credentials clears old secret headers when ${replacing ? 'replacing credentials' : 'adding a provider'}`, async t => {
    const ui = await setup(t);
    const path = '/api/v1/voice/providers/vp_added_1/secrets';
    const priorHeader = 'fixture-old-draft-secret-header';
    const nextHeader = 'fixture-new-draft-secret-header';
    await ui.click('voice-provider-add');
    await ui.fill('voice-provider-name', 'Switch custom header');
    await ui.fill('voice-provider-protocol', 'deepgram-live');
    await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
    await ui.click('voice-header-add');
    await ui.fill('voice-header-0-name', 'X-Speech-Token');
    await ui.click('voice-header-0-secret');
    await ui.click('voice-header-add');
    await ui.fill('voice-header-1-name', 'X-Region');
    await ui.fill('voice-header-1-value', 'fixture-region');
    if (replacing) {
      await ui.fill('voice-provider-api-key', 'fixture-stored-deepgram-key');
      await ui.fill('voice-header-0-value', 'fixture-stored-deepgram-header');
      await ui.click('voice-provider-save', ui.whenRequest('PUT', path));
      await ui.click('voice-provider-edit-vp_added_1');
      await ui.click('voice-provider-replace-credentials');
    }
    await ui.fill('voice-header-0-value', priorHeader);
    await ui.fill('voice-provider-protocol', 'elevenlabs-realtime-stt');
    assert.equal(ui.control('voice-header-0-value').value, '');
    assert.equal(ui.control('voice-header-1-value').value, 'fixture-region');
    await ui.fill('voice-provider-api-key', 'fixture-new-scribe-key');
    await ui.click('voice-provider-save');
    assert.match(ui.content('voice-provider-editor'), /Enter every secret header value/);
    assert.equal(ui.requests.filter(request => request.method === 'PUT' && request.path === path).length, replacing ? 1 : 0);
    await ui.fill('voice-header-0-value', nextHeader);
    await ui.click('voice-provider-save', ui.whenRequest('PUT', path, replacing ? 2 : 1));
    const saved = ui.expectSave(replacing ? 'PUT' : 'POST', replacing ? '/voice/providers/vp_added_1' : '/voice/providers');
    assert.equal(saved.location.url, 'https://api.elevenlabs.io');
    assert.deepEqual(saved.headers, [
      { name: 'X-Speech-Token', value: '', secret: true }, { name: 'X-Region', value: 'fixture-region', secret: false },
    ]);
    const binding = ui.expectSave('PUT', '/voice/providers/vp_added_1/secrets');
    assert.deepEqual(JSON.parse(await decryptVaultCommand(binding.sealed, ui.keyring)).body, {
      api_key: 'fixture-new-scribe-key', secret_headers: [{ name: 'X-Speech-Token', value: nextHeader }],
    });
    assert.ok(ui.requests.every(request => !request.body.includes(priorHeader) && !request.body.includes(nextHeader)));
  });
}

uiTest('switching realtime to batch Scribe saves a batch model', async t => {
  const ui = await setup(t);
  await ui.click('voice-provider-add');
  await ui.fill('voice-provider-name', 'Batch transcription');
  await ui.fill('voice-provider-protocol', 'elevenlabs-realtime-stt');
  assert.equal(ui.control('voice-provider-model').value, 'scribe_v2_realtime');
  await ui.fill('voice-provider-protocol', 'elevenlabs-speech-to-text');
  await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
  await ui.click('voice-provider-save');
  const saved = ui.expectSave('POST', '/voice/providers');
  assert.equal(saved.protocol, 'elevenlabs-speech-to-text');
  assert.equal(saved.model, 'scribe_v2');
});

for (const live of [
  { protocol: 'deepgram-live', label: 'Deepgram', authStyle: 'token', authName: '', url: 'https://api.deepgram.com', model: '' },
  { protocol: 'elevenlabs-realtime-stt', label: 'ElevenLabs realtime', authStyle: 'header', authName: 'xi-api-key', url: 'https://api.elevenlabs.io', model: 'scribe_v2_realtime' },
]) {
  uiTest(`save a ${live.label} provider with sealed auth and send PCM from Test STT`, async t => {
    const ui = await setup(t);
    const key = 'fixture-live-key-only';
    await ui.click('voice-provider-add');
    await ui.fill('voice-provider-name', 'Live transcription');
    await ui.fill('voice-provider-protocol', live.protocol);
    assert.equal(await ui.selected('voice-provider-auth-style'), live.authStyle);
    assert.equal(ui.control('voice-provider-base-path').value, '/v1');
    assert.equal(ui.control('voice-location-url').value, live.url);
    await ui.fill('voice-location-bridge-id', voiceFixtureBridge);
    await ui.fill('voice-provider-api-key', key);
    await ui.click('voice-provider-save', ui.whenRequest('PUT', '/api/v1/voice/providers/vp_added_1/secrets'));
    const saved = ui.expectSave('POST', '/voice/providers');
    assert.equal(saved.protocol, live.protocol);
    assert.equal(saved.auth_style, live.authStyle);
    assert.equal(saved.auth_name, live.authName);
    assert.equal(saved.model, live.model);
    const binding = ui.expectSave('PUT', '/voice/providers/vp_added_1/secrets');
    assert.equal(JSON.parse(await decryptVaultCommand(binding.sealed, ui.keyring)).body.api_key, key);
    assert.ok(ui.requests.every(request => !request.body.includes(key)));

    // The DOM fixture has no audio decoder. Keep the conversion and actual
    // request path real, substituting only the browser's decoded audio.
    Object.defineProperty(globalThis, 'OfflineAudioContext', { configurable: true, value: class {
      constructor(channels: number, _frames: number, rate: number) {
        assert.equal(channels, 1);
        assert.equal(rate, 16000);
      }
      async decodeAudioData(input: ArrayBuffer) {
        assert.deepEqual(new Uint8Array(input), sample);
        return { length: 2, numberOfChannels: 1, getChannelData: () => Float32Array.of(-0.5, 0.5) };
      }
    } });
    t.after(() => Reflect.deleteProperty(globalThis, 'OfflineAudioContext'));
    const path = '/voice/providers/vp_added_1/test';
    await ui.click('voice-test-stt', ui.whenRequest('POST', '/api/v1' + path));
    const sent = ui.expectSave('POST', path);
    assert.equal(sent.op, 'stt');
    const wav = Buffer.from(sent.audio_b64, 'base64');
    assert.equal(wav.toString('ascii', 0, 4), 'RIFF');
    assert.equal(wav.readUInt32LE(24), 16000);
    assert.equal(wav.readInt16LE(44), -16384);
    assert.equal(wav.readInt16LE(46), 16384);
  });
}
