import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createServer } from 'vite';
import { assertCallButton } from './helpers/voiceCallButtons.mjs';

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), 'voice-mobile-browser-'));
let browser, server;
try {
  server = await createServer({
    cacheDir, clearScreen: false,
    // A fresh fixture cache needs only the voice page's modules. Avoid
    // scanning the unrelated app entries before our readiness checkpoint.
    optimizeDeps: { entries: ['tests/fixtures/voice-call.html'] },
    server: { port: 0, host: '127.0.0.1', hmr: false },
  });
  await server.listen();
  const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
  browser = await chromium.launch({
    executablePath: process.env.CHROMIUM_EXECUTABLE, headless: true,
    args: ['--no-sandbox', '--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'],
  });
  const devices = [
    ['legacy-queue-profile', 320, 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Version/18.0 Mobile/15E148 Safari/604.1'],
    ['opus-failure', 390, 'Mozilla/5.0 (Linux; Android 14; Pixel 7) AppleWebKit/537.36 Chrome/136.0.0.0 Mobile Safari/537.36'],
  ];
  for (const [scenario, width, userAgent] of devices) {
    const page = await browser.newPage({
      viewport: { width, height: 700 }, isMobile: true, hasTouch: true, userAgent,
    });
    page.setDefaultTimeout(10_000);
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.addInitScript(() => {
      // Force capability absence on the iOS-shaped fixture. Android will
      // advertise support then hit a runtime encoder failure in the fake.
      if (navigator.userAgent.includes('iPhone')) Object.defineProperty(window, 'AudioEncoder', { value: undefined });
      window.copiedVoiceDiagnostics = [];
      const clipboard = navigator.userAgent.includes('iPhone') ? {
        writeText(text) {
          if (!navigator.userActivation.isActive || window.denyVoiceCopy) {
            return Promise.reject(new Error('Clipboard write denied'));
          }
          window.copiedVoiceDiagnostics.push(text);
          return Promise.resolve();
        },
      } : undefined;
      Object.defineProperty(navigator, 'clipboard', { value: clipboard, configurable: true });
      document.execCommand = command => {
        const selected = document.activeElement;
        if (command !== 'copy' || !navigator.userActivation.isActive || window.denyVoiceCopy ||
          !(selected instanceof HTMLTextAreaElement)) return false;
        window.copiedVoiceDiagnostics.push(selected.value.slice(selected.selectionStart, selected.selectionEnd));
        return true;
      };
      const resume = AudioContext.prototype.resume;
      AudioContext.prototype.resume = function () {
        if (window.requireResumeTap) {
          window.requireResumeTap = false;
          window.resumeTapRequired = true;
          return Promise.reject(new DOMException('Resume requires a tap', 'NotAllowedError'));
        }
        return resume.call(this);
      };
      window.wakeEvents = [];
      Object.defineProperty(navigator, 'wakeLock', { value: {
        async request(type) {
          window.wakeEvents.push('request:' + type);
          assertVisible();
          const lock = new EventTarget();
          lock.released = false;
          lock.release = async () => {
            assertNotReleased(lock);
            lock.released = true;
            window.wakeEvents.push('release');
            lock.dispatchEvent(new Event('release'));
          };
          return lock;
        },
      } });
      function assertVisible() {
        if (document.visibilityState === 'hidden') throw new Error('wake lock requested while hidden');
      }
      function assertNotReleased(lock) {
        if (lock.released) throw new Error('wake lock released twice');
      }
    });
    await page.route('**/api/v1/**', route => {
      const isProfile = new URL(route.request().url()).pathname === '/api/v1/voice/profile';
      return route.fulfill({ json: { data: isProfile ? {
        enabled: true, stt_provider_id: 'stt', tts_provider_id: 'tts',
        interrupt_policy: scenario === 'legacy-queue-profile' ? 'queue' : 'cancel',
      } : [] } });
    });
    await page.route('**/*', route => new URL(route.request().url()).origin === origin ? route.fallback() : route.abort());
    await page.goto(origin + '/tests/fixtures/voice-call.html?mobile=' + scenario);
    const q = id => page.locator('[data-debug-id="' + id + '"]:visible').first();
    const phase = text => q('voice-call-phase').getByText(text, { exact: true }).waitFor();
    const waitActivity = (name, count = 1) => page.waitForFunction(([name, count]) =>
      window.fixture.activity.filter(event => event === name).length === count, [name, count]);
    await page.locator('[data-debug-id="conversation-call-btn"][aria-disabled="false"]:visible').waitFor()
      .catch(error => { throw new Error('Call fixture did not initialize: ' + errors.join('; '), { cause: error }); });
    assert.equal(await page.locator('audio').count(), 0);
    assert.deepEqual(await page.evaluate(() => window.wakeEvents), []);
    await q('conversation-call-btn').tap();
    await q('voice-call-caption').getByText(/Waking up/).waitFor();
    await waitActivity('desktop:attach:' + (scenario === 'legacy-queue-profile' ? 'pcm' : 'opus'));
    assert.equal(await page.evaluate(() => document.querySelector('audio')?.srcObject?.getAudioTracks().length), 1);
    await page.evaluate(() => window.fixture.ready('desktop'));
    await phase('Listening');
    await waitActivity('desktop:capture.open');

    await page.evaluate(() => window.fixture.reportVoiceError('desktop'));
    await q('conversation-call-strip').getByRole('alert').getByText('Could not reach the reply playback service.', { exact: true }).waitFor();
    const copy = q('voice-copy-diagnostics');
    const copyBox = await copy.boundingBox();
    assert.ok(copyBox && copyBox.height >= 44 && copyBox.x >= 0 && copyBox.x + copyBox.width <= width);
    await copy.tap();
    await q('conversation-call-strip').getByText('Voice diagnostics copied', { exact: true }).waitFor();
    const [diagnostics] = await page.evaluate(() => window.copiedVoiceDiagnostics);
    assert.match(diagnostics, /playback[.]context_state .*"route":"media_element"/);
    assert.match(diagnostics, /relay[.]error .*"code":"voice_tts_connection_failed"/);
    assert.doesNotMatch(diagnostics, /private-voice-fixture-token/);
    await q('voice-call-dismiss-error').tap();

    const returnBox = await q('voice-status-return-link').boundingBox();
    assert.ok(returnBox && returnBox.height >= 40 && returnBox.x >= 0 && returnBox.x + returnBox.width <= width);
    const hitAreas = {};
    for (const surface of ['call', 'status']) {
      for (const [action, label] of [['mute', 'Mute speech to agent (voice commands stay on)'], ['hangup', 'Hang up']]) {
        const id = `voice-${surface}-${action}-btn`;
        hitAreas[id] = await assertCallButton(page, id, label, 44);
      }
    }
    await q('voice-call-mute-btn').tap();
    assert.equal(await q('voice-call-mute-btn').getAttribute('aria-pressed'), 'true');
    assert.equal(await q('voice-status-mute-btn').getAttribute('aria-pressed'), 'true');
    if (width === 390 && process.env.VOICE_EVIDENCE_DIR) {
      await fs.mkdir(process.env.VOICE_EVIDENCE_DIR, { recursive: true });
      await page.screenshot({ path: path.join(process.env.VOICE_EVIDENCE_DIR, 'call-controls-390.png'),
        scale: 'css', animations: 'disabled' });
    }
    await q('fixture-route-scout').tap();
    await q('conversation-call-strip').waitFor({ state: 'hidden' });
    await q('voice-status-return-link').getByText('Atlas').waitFor();
    await q('voice-status-return-link').tap();
    await phase('Listening');

    await page.evaluate(() => window.fixture.visibility('hidden'));
    await phase('Paused');
    await waitActivity('desktop:capture.close');
    hitAreas['voice-call-resume-btn'] = await assertCallButton(page, 'voice-call-resume-btn', 'Resume', 44);
    const pausedLayout = await q('conversation-call-strip').evaluate(strip => {
      const bounds = id => strip.querySelector(`[data-debug-id="${id}"]`)?.getBoundingClientRect();
      const resume = bounds('voice-call-resume-btn');
      const waveform = bounds('voice-playback-waveform');
      const mute = bounds('voice-call-mute-btn');
      const hangup = bounds('voice-call-hangup-btn');
      return {
        waveformWidth: waveform?.width ?? 0,
        gap: mute && waveform ? mute.left - waveform.right : null,
        resumeToMute: mute && resume ? mute.left - resume.right : Infinity,
        controlsFit: resume?.left >= 0 && hangup?.right <= window.innerWidth,
      };
    });
    assert.ok(pausedLayout.controlsFit, 'paused actions remain tappable at ' + width + 'px');
    if (width >= 390 || pausedLayout.waveformWidth > 0) {
      assert.ok(pausedLayout.waveformWidth > 0, 'paused trace fills the space between Resume and Mute');
      assert.equal(pausedLayout.gap, 8, 'paused trace ends 8 CSS pixels before Mute');
    } else {
      assert.ok(pausedLayout.resumeToMute <= 16, 'controls use the available space if the trace collapses');
    }
    assert.deepEqual(await page.evaluate(() => window.wakeEvents), ['request:screen', 'release']);
    assert.equal(await page.evaluate(() => document.querySelector('audio')?.paused), true);
    await page.evaluate(requireTap => {
      window.requireResumeTap = requireTap;
      window.fixture.visibility('visible');
    }, scenario === 'legacy-queue-profile');
    if (scenario === 'legacy-queue-profile') {
      await page.waitForFunction(() => window.resumeTapRequired);
      await phase('Paused');
      assert.equal(await page.evaluate(() => window.fixture.activity.filter(event => event === 'desktop:capture.open').length), 1);
      await q('voice-call-resume-btn').tap();
    }
    await waitActivity('desktop:capture.open', 2);
    await phase('Listening');
    assert.equal(await q('voice-call-mute-btn').getAttribute('aria-pressed'), 'true');
    await q('voice-call-mute-btn').tap();

    if (scenario === 'opus-failure') {
      await page.evaluate(() => window.fixture.speak());
      await q('conversation-call-strip').getByRole('alert').getByText(/Reconnecting with PCM/).waitFor();
      hitAreas['voice-call-dismiss-error'] = await assertCallButton(page, 'voice-call-dismiss-error', 'Dismiss', 44);
      await waitActivity('desktop:attach:pcm');
      await waitActivity('desktop:capture.open', 3);
      await page.evaluate(() => window.fixture.speak());
      await page.waitForFunction(() => window.fixture.transcripts.length === 1);
      assert.equal(await page.evaluate(() => window.fixture.transcripts[0].body), 'Check the build status');
      assert.ok(await page.evaluate(() => window.fixture.uplink.every(n => n === 1541)));
    } else {
      await page.evaluate(() => window.fixture.longReply());
      const composer = page.getByRole('textbox', { name: 'Message' });
      await composer.fill('Give me a longer answer');
      await composer.press('Enter');
      await phase('Speaking');
      await page.waitForFunction(() => window.fixture.heldTailAudible());
      // A saved queue profile must still ignore pure echo and interrupt on real words.
      await page.evaluate(() => {
        window.fixture.startBarge();
        window.fixture.finishBarge('You heard this. This tail was not heard.');
      });
      await waitActivity('desktop:speech.end');
      assert.equal(await page.evaluate(() => window.fixture.transcripts.length), 1);
      assert.equal(await page.evaluate(() => window.fixture.activity.includes('desktop:barge_in')), false);
      await page.evaluate(() => {
        window.fixture.startBarge();
        window.fixture.finishBarge('You heard this. This tail was not heard. Please check the logs');
      });
      await waitActivity('desktop:speech.end', 2);
      await waitActivity('desktop:cancelAgent');
      await page.waitForFunction(() => window.fixture.transcripts.length === 2);
      assert.equal(await page.evaluate(() => window.fixture.transcripts.at(-1).body), 'Please check the logs');
      assert.ok(await page.evaluate(() => window.fixture.activity.includes('desktop:barge_in')));
    }

    // The diagnostic action remains available after a call with a visible error.
    await page.evaluate(() => window.fixture.reportVoiceError('desktop'));
    await q('voice-status-hangup-btn').tap();
    await q('voice-status-indicator').waitFor({ state: 'hidden' });
    assert.equal(await page.locator('audio').count(), 0);
    await page.evaluate(() => { window.denyVoiceCopy = true; });
    await copy.tap();
    const manual = page.getByRole('textbox', { name: 'Voice diagnostics' });
    await manual.waitFor();
    assert.match(await manual.inputValue(), /call[.]end/);
    assert.deepEqual(await page.evaluate(() => window.wakeEvents), ['request:screen', 'release', 'request:screen', 'release']);
    assert.deepEqual(errors, []);
    await page.close();
    console.log(JSON.stringify({ viewport: width, hitAreas }));
    console.log('PASS ' + scenario + ' mobile browser viewport ' + width);
  }
} finally {
  await browser?.close();
  await server?.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}
