import assert from 'node:assert/strict';
import { test } from 'node:test';
import { JSDOM } from 'jsdom';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { VoiceDebugAlerts, VoiceDebugSpeakerDecisions } from '../src/ui/components/voice/VoiceDebugCard.tsx';
import { downloadVoiceDebugReport, uploadVoiceDebugReport, voiceDebugFilename } from '../src/ui/services/voice/debugExport.ts';
import { VoiceDebugRecorder, voiceDebugSetting } from '../src/ui/services/voice/debugReport.ts';
import { keyringFromHex } from './helpers/vaultTestKeyring.ts';
import { setExpectedUserId } from '../src/ui/utils/expectedUser.ts';
import { base64ToBytes, decryptVaultText, setActiveVaultKey } from '../src/ui/utils/vaultCrypto.ts';

test('voice recording defaults off and the toggle stays local to the user and device', t => {
  const browser = new JSDOM('', { url: 'https://test.invalid' });
  t.after(() => browser.window.close());
  const previous = Object.getOwnPropertyDescriptor(globalThis, 'localStorage');
  Object.defineProperty(globalThis, 'localStorage', { configurable: true, value: browser.window.localStorage });
  t.after(() => { if (previous) Object.defineProperty(globalThis, 'localStorage', previous); else Reflect.deleteProperty(globalThis, 'localStorage'); });
  assert.equal(voiceDebugSetting('alice'), false);
  assert.equal(voiceDebugSetting('alice', true), true);
  assert.equal(voiceDebugSetting('bob'), false);
  assert.equal(voiceDebugSetting(''), false);
  assert.equal(voiceDebugSetting('alice'), true);
  assert.equal(voiceDebugSetting('alice', false), false);
});

test('the report caps retained transcript bytes and still reports omitted events', () => {
  const recorder = new VoiceDebugRecorder();
  const text = '🤖'.repeat(10000);
  for (let i = 0; i < 3000; i++) recorder.add('reply_observation', { text });
  const report = recorder.finish({ hangup: true });
  assert.equal(report.counts.reply_observation, 3000);
  assert.ok(report.entries.length < 100);
  assert.equal(report.omitted + report.entries.length, 3001);
  assert.ok(Buffer.byteLength(JSON.stringify(report)) < 1024 * 1024);
  assert.ok(report.endedAt);
});

test('a first failure after the recorder fills counts as an omitted alert', () => {
  const recorder = new VoiceDebugRecorder();
  for (let i = 0; i < 3000; i++) recorder.add('reply_observation', { text: 'Ordinary activity' });
  recorder.add('error', { code: 'socket_failure', message: 'Connection lost' });
  const report = recorder.finish({ hangup: true });
  assert.equal(report.counts.error, 1);
  assert.equal(report.omittedAlerts, 1);
  assert.ok(!report.entries.some(entry => entry.kind === 'error'));
  const summary = renderToStaticMarkup(createElement(VoiceDebugAlerts, { report }));
  assert.match(summary, /1 error or warning.*omitted by the report limit/);
  assert.doesNotMatch(summary, /No errors or warnings recorded/);
});

test('the voice debug card shows individual matches and distinguishes rejection from unavailable scores', () => {
  const recorder = new VoiceDebugRecorder();
  recorder.add('speaker_decision', { accepted: true, score: 0.838, threshold: 0.65, verificationMs: 105.2 });
  recorder.add('speaker_decision', { accepted: false, score: 0, threshold: 0.65, reason: 'below threshold' });
  recorder.add('speaker_decision', { accepted: false, reason: 'not enough clear speech' });
  const markup = renderToStaticMarkup(createElement(VoiceDebugSpeakerDecisions, { report: recorder.snapshot() }));
  assert.match(markup, /Accepted \(score 0\.838, threshold 0\.65\).*105 ms verification/);
  assert.match(markup, /Rejected \(score 0\.000, threshold 0\.65\).*below threshold/);
  assert.match(markup, /Rejected \(no score\).*not enough clear speech/);
});

test('export uploads only vault-armored metadata and JSON, and can download the same report locally', async t => {
  const key = await keyringFromHex('7a'.repeat(32), 'report-owner');
  setExpectedUserId('report-owner');
  setActiveVaultKey(key);
  t.after(() => { setActiveVaultKey(null); setExpectedUserId(''); });
  const recorder = new VoiceDebugRecorder();
  recorder.add('stt_result', { text: 'Private spoken content' });
  const report = recorder.finish({ hangup: true });
  const wire = await uploadVoiceDebugReport(report, async artifact => artifact);
  assert.equal(wire.mime, 'application/json');
  assert.match(wire.name, /^vault:v2:/);
  assert.equal(await decryptVaultText(wire.name, key), voiceDebugFilename(report));
  const sealed = new TextDecoder().decode(base64ToBytes(wire.contentBase64));
  assert.match(sealed, /^vault:v2:/);
  assert.equal(sealed.includes('Private spoken content'), false);
  assert.deepEqual(JSON.parse(await decryptVaultText(sealed, key)), JSON.parse(JSON.stringify(report)));

  const browser = new JSDOM('');
  t.after(() => browser.window.close());
  const previous = Object.getOwnPropertyDescriptor(globalThis, 'document');
  Object.defineProperty(globalThis, 'document', { configurable: true, value: browser.window.document });
  t.after(() => { if (previous) Object.defineProperty(globalThis, 'document', previous); else Reflect.deleteProperty(globalThis, 'document'); });
  let file: Blob | undefined;
  let filename = '';
  t.mock.method(URL, 'createObjectURL', (blob: Blob) => { file = blob; return 'blob:fixture'; });
  t.mock.method(URL, 'revokeObjectURL', () => {});
  t.mock.method(browser.window.HTMLAnchorElement.prototype, 'click', function (this: HTMLAnchorElement) { filename = this.download; });
  t.mock.timers.enable({ apis: ['setTimeout'] });
  downloadVoiceDebugReport(report);
  t.mock.timers.tick(1000);
  assert.equal(filename, voiceDebugFilename(report));
  assert.equal(file?.type, 'application/json');
  assert.equal(await file?.text(), JSON.stringify(report));

  const pending = uploadVoiceDebugReport(report, async () => assert.fail('Never upload after the account changes'));
  setExpectedUserId('another-user');
  await assert.rejects(pending, /account changed/);
  setExpectedUserId('report-owner');
  setActiveVaultKey(null);
  await assert.rejects(() => uploadVoiceDebugReport(report, async () => assert.fail('Never upload a locked report')), /Unlock the vault/);
});
