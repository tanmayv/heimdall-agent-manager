import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createServer } from 'vite';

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
    ['queue', 320, 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Version/18.0 Mobile/15E148 Safari/604.1'],
    ['opus-failure', 393, 'Mozilla/5.0 (Linux; Android 14; Pixel 7) AppleWebKit/537.36 Chrome/136.0.0.0 Mobile Safari/537.36'],
  ];
  for (const [scenario, width, userAgent] of devices) {
    const page = await browser.newPage({ viewport: { width, height: 700 }, isMobile: true, hasTouch: true, userAgent });
    page.setDefaultTimeout(10_000);
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.addInitScript(() => {
      // Force capability absence on the iOS-shaped fixture. Android will
      // advertise support then hit a runtime encoder failure in the fake.
      if (navigator.userAgent.includes('iPhone')) Object.defineProperty(window, 'AudioEncoder', { value: undefined });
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
        interrupt_policy: scenario === 'queue' ? 'queue' : 'cancel',
      } : [] } });
    });
    await page.goto(origin + '/tests/fixtures/voice-call.html?mobile=' + scenario, { waitUntil: 'commit' });
    const q = id => page.locator('[data-debug-id="' + id + '"]:visible').first();
    const phase = text => q('voice-call-phase').getByText(text, { exact: true }).waitFor();
    const waitActivity = (name, count = 1) => page.waitForFunction(([name, count]) =>
      window.fixture.activity.filter(event => event === name).length === count, [name, count]);
    await page.waitForFunction(() => document.querySelector('[data-debug-id="conversation-call-btn"]')?.getAttribute('aria-disabled') === 'false');
    assert.equal(await page.locator('audio').count(), 0);
    assert.deepEqual(await page.evaluate(() => window.wakeEvents), []);
    await q('conversation-call-btn').tap();
    await q('voice-call-caption').getByText(/Waking up/).waitFor();
    await waitActivity('desktop:attach:' + (scenario === 'queue' ? 'pcm' : 'opus'));
    assert.equal(await page.evaluate(() => document.querySelector('audio')?.srcObject?.getAudioTracks().length), 1);
    await page.evaluate(() => window.fixture.ready('desktop'));
    await phase('Listening');
    await waitActivity('desktop:capture.open');

    for (const id of ['voice-call-mute-btn', 'voice-call-hangup-btn', 'voice-status-return-link', 'voice-status-hangup-btn']) {
      const box = await q(id).boundingBox();
      assert.ok(box && box.height >= 40 && box.x >= 0 && box.x + box.width <= width, id + ' remains tappable at ' + width + 'px');
    }
    await q('voice-call-mute-btn').tap();
    await q('voice-call-mute-btn').getByText('Unmute', { exact: true }).waitFor();
    await q('fixture-route-scout').tap();
    await q('conversation-call-strip').waitFor({ state: 'hidden' });
    await q('voice-status-return-link').getByText('Atlas').waitFor();
    await q('voice-status-return-link').tap();
    await phase('Listening');

    await page.evaluate(() => window.fixture.visibility('hidden'));
    await phase('Paused');
    await waitActivity('desktop:capture.close');
    assert.deepEqual(await page.evaluate(() => window.wakeEvents), ['request:screen', 'release']);
    assert.equal(await page.evaluate(() => document.querySelector('audio')?.paused), true);
    await page.evaluate(requireTap => {
      window.requireResumeTap = requireTap;
      window.fixture.visibility('visible');
    }, scenario === 'queue');
    if (scenario === 'queue') {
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
      // A complete echo is dropped. A mixed transcript is kept but must
      // neither cancel nor post until the previous answer finishes playing.
      await page.evaluate(() => {
        window.fixture.startBarge();
        window.fixture.finishBarge('You heard this. This tail was not heard.');
      });
      await waitActivity('desktop:speech.end');
      await page.evaluate(() => {
        window.fixture.startBarge();
        window.fixture.finishBarge('You heard this. This tail was not heard. Please check the logs');
      });
      await waitActivity('desktop:speech.end', 2);
      assert.equal(await page.evaluate(() => window.fixture.transcripts.length), 1);
      assert.equal(await page.evaluate(() => window.fixture.activity.includes('desktop:barge_in')), false);
      await page.evaluate(() => window.fixture.finishLongReply());
      await page.waitForFunction(() => window.fixture.transcripts.length === 2);
      assert.equal(await page.evaluate(() => window.fixture.transcripts.at(-1).body), 'Please check the logs');
      assert.equal(await page.evaluate(() => window.fixture.activity.includes('desktop:cancelAgent')), false);
    }

    await q('voice-status-hangup-btn').tap();
    await q('voice-status-indicator').waitFor({ state: 'hidden' });
    assert.equal(await page.locator('audio').count(), 0);
    assert.deepEqual(await page.evaluate(() => window.wakeEvents), ['request:screen', 'release', 'request:screen', 'release']);
    assert.deepEqual(errors, []);
    await page.close();
    console.log('PASS ' + scenario + ' mobile browser viewport ' + width);
  }
} finally {
  await browser?.close();
  await server?.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}
