// Optional real Chromium smoke and screenshots using the installed Playwright runner.
// PLAYWRIGHT_MODULE, CHROMIUM and VOICE_SCREENSHOT_DIR are absolute local paths.
import assert from 'node:assert/strict';
import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createServer } from 'vite';
import { checkSpeakerLock } from '../helpers/speakerLockBrowser.mjs';

const { PLAYWRIGHT_MODULE, CHROMIUM, VOICE_SCREENSHOT_DIR } = process.env;
assert.ok(PLAYWRIGHT_MODULE && CHROMIUM && VOICE_SCREENSHOT_DIR, 'Set PLAYWRIGHT_MODULE, CHROMIUM and VOICE_SCREENSHOT_DIR');
const { chromium } = await import(pathToFileURL(PLAYWRIGHT_MODULE).href);
await mkdir(VOICE_SCREENSHOT_DIR, { recursive: true });
const fixturePath = '/__voice-fixture';
const server = await createServer({
  cacheDir: join(VOICE_SCREENSHOT_DIR, 'vite-cache'),
  server: { host: '127.0.0.1', port: 0, hmr: false, open: false },
  plugins: [{
    name: 'voice-settings-browser-fixture',
    configureServer(vite) {
      vite.middlewares.use(async (req, res, next) => {
        if (req.url !== fixturePath) return next();
        const html = await vite.transformIndexHtml(fixturePath,
          '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Voice settings fixture</title><body><div id="root"></div><script type="module" src="/tests/helpers/voiceSettingsBrowser.tsx"></script></body></html>');
        res.setHeader('Content-Type', 'text/html');
        res.end(html);
      });
    },
  }],
});
let browser;
try {
  await server.listen();
  const address = server.httpServer.address();
  assert.ok(address && typeof address !== 'string');
  const url = 'http://127.0.0.1:' + address.port + fixturePath;
  browser = await chromium.launch({ executablePath: CHROMIUM, args: ['--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'] });
  const byId = (page, id) => page.locator('[data-debug-id="' + id + '"]');
  // The voice editors use the DS Select (a combobox button + listbox), not a native <select>.
  const chooseValue = async (page, id, value) => {
    await byId(page, id).click();
    await page.locator('[role="option"][data-value="' + value + '"]').click();
    assert.equal(await byId(page, id).getAttribute('data-value'), value);
  };
  const locally = page => page.route('**/*', route => new URL(route.request().url()).origin === new URL(url).origin ? route.continue() : route.abort());
  const assertFits = page => byId(page, 'voice-settings').evaluate(panel => {
    const { clientWidth } = document.documentElement;
    const bounds = panel.getBoundingClientRect();
    const selector = 'button,input,select,summary,textarea,audio';
    const overflow = [...panel.querySelectorAll(selector)].filter(control => {
      const box = control.getBoundingClientRect();
      return box.width > 1 && (box.left < bounds.left - 1 || box.right > Math.min(clientWidth, bounds.right) + 1);
    }).map(control => control.dataset.debugId || control.tagName);
    return bounds.width <= clientWidth && panel.scrollWidth <= panel.clientWidth + 1 && overflow.length === 0;
  });
  async function deepgramTests(page, source, viewport) {
    await chooseValue(page, 'voice-test-stt-provider', 'vp_deepgram');
    let sentClip;
    for (const [button, status] of [
      ['stt', 'Transcription passed.'],
      ['roundtrip', 'Round trip passed. Play the spoken transcript below.'],
    ]) {
      const previous = await page.evaluate(() => window.voiceFixtureRequests.length);
      await byId(page, 'voice-test-' + button).click();
      const panel = byId(page, 'voice-test-panel');
      await panel.getByText(status, { exact: true }).or(panel.getByRole('alert')).waitFor();
      assert.equal(await panel.getByRole('alert').count(), 0, await panel.innerText());
      const requests = await page.evaluate(start => window.voiceFixtureRequests.slice(start)
        .filter(request => request.path.endsWith('/test')), previous);
      assert.deepEqual(requests.map(request => request.path), button === 'stt'
        ? ['/api/v1/voice/providers/vp_deepgram/test']
        : ['/api/v1/voice/providers/vp_deepgram/test', '/api/v1/voice/providers/vp_tts/test']);
      const [stt, tts] = requests.map(request => JSON.parse(request.body));
      assert.equal(stt.op, 'stt');
      const wav = Buffer.from(stt.audio_b64, 'base64');
      assert.equal(wav.toString('ascii', 0, 4), 'RIFF');
      assert.equal(wav.readUInt32LE(4), wav.length - 8);
      assert.equal(wav.toString('ascii', 8, 16), 'WAVEfmt ');
      assert.equal(wav.readUInt32LE(16), 16);
      assert.equal(wav.readUInt16LE(20), 1, 'PCM');
      assert.equal(wav.readUInt16LE(22), 1, 'mono');
      assert.equal(wav.readUInt32LE(24), 16000);
      assert.equal(wav.readUInt32LE(28), 32000);
      assert.equal(wav.readUInt16LE(32), 2);
      assert.equal(wav.readUInt16LE(34), 16, 'linear16');
      assert.equal(wav.toString('ascii', 36, 40), 'data');
      const pcmBytes = wav.readUInt32LE(40);
      assert.equal(pcmBytes, wav.length - 44);
      assert.ok(pcmBytes > 0 && pcmBytes <= 320000 && pcmBytes % 2 === 0);
      assert.ok(wav.subarray(44).some(byte => byte !== 0), 'clip is not silent');
      if (sentClip) assert.ok(wav.equals(sentClip), 'STT and Round trip use the same selected clip');
      sentClip = wav;
      if (tts) {
        assert.deepEqual(tts, { op: 'tts', text: 'Heimdall test transcript' });
        await page.waitForFunction(() => document.querySelector('[data-debug-id="voice-test-audio"]')?.readyState >= 2);
      }
      console.log(`Deepgram ${viewport} ${source} ${button}: ${pcmBytes} bytes of PCM`);
    }
    return sentClip;
  }
  async function captureClip(page) {
    await byId(page, 'voice-test-record').click();
    const panel = byId(page, 'voice-test-panel');
    await page.getByText('Test clip: Recorded clip').or(panel.getByRole('alert')).waitFor({ timeout: 15000 });
    assert.match(await panel.innerText(), /Test clip: Recorded clip/);
  }

  async function respondToDiscard(page, confirm, action) {
    const warning = page.waitForEvent('dialog').then(async dialog => {
      const message = dialog.message();
      if (confirm) await dialog.accept();
      else await dialog.dismiss();
      assert.match(message, /Discard unsaved voice provider changes/);
    });
    await Promise.all([warning, action()]);
  }
  const captureSettings = async (page, label) => {
    const capture = async (section, suffix, block = 'start') => {
      await byId(page, section).evaluate((target, block) => target.scrollIntoView({ block }), block);
      assert.ok(await assertFits(page), suffix + ' fits at ' + label);
      await page.screenshot({ path: join(VOICE_SCREENSHOT_DIR, label + '-settings-' + suffix + '.png') });
    };
    await capture('voice-providers', 'providers');
    await byId(page, 'voice-profile-timing-summary').click();
    await capture('voice-profile-vad-threshold', 'call-behavior', 'center');
    await byId(page, 'voice-profile-timing-summary').click();
    await capture('voice-test-panel', 'tests');
    await byId(page, 'voice-provider-add').click();
    await chooseValue(page, 'voice-provider-kind', 'tts');
    await chooseValue(page, 'voice-provider-protocol', 'elevenlabs-stream-input');
    await capture('voice-provider-protocol', 'elevenlabs', 'center');
    await respondToDiscard(page, true, () => byId(page, 'voice-provider-editor-close').click());
    await byId(page, 'voice-provider-editor').waitFor({ state: 'detached' });
    await byId(page, 'voice-provider-add').click();
    await chooseValue(page, 'voice-provider-protocol', 'elevenlabs-realtime-stt');
    assert.equal(await byId(page, 'voice-provider-model').inputValue(), 'scribe_v2_realtime');
    assert.equal(await byId(page, 'voice-provider-auth-name').inputValue(), 'xi-api-key');
    assert.equal(await byId(page, 'voice-location-url').inputValue(), 'https://api.elevenlabs.io');
    await capture('voice-provider-protocol', 'scribe-realtime', 'center');
    await respondToDiscard(page, true, () => byId(page, 'voice-provider-editor-close').click());
    await byId(page, 'voice-provider-editor').waitFor({ state: 'detached' });
  };
  const wide = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
  await locally(wide);
  await wide.goto(url + '#/settings/voice');
  await byId(wide, 'voice-provider-row-vp_stt').waitFor();
  await wide.screenshot({ path: join(VOICE_SCREENSHOT_DIR, 'voice-settings-desktop.png') });

  await captureSettings(wide, '1440');
  await byId(wide, 'voice-provider-edit-vp_tts').click();
  const desktopModel = wide.getByRole('combobox', { name: 'Model', exact: true });
  await desktopModel.press('ArrowDown');
  await wide.getByRole('option', { name: 'fixture-kokoro' }).waitFor();
  await desktopModel.press('Home');
  await desktopModel.press('ArrowDown');
  await desktopModel.press('Enter');
  assert.match(await desktopModel.innerText(), /fixture-kokoro/);
  await byId(wide, 'voice-provider-editor-close').click();

  const phone = await browser.newContext({
    viewport: { width: 390, height: 844 }, screen: { width: 390, height: 844 },
    isMobile: true, hasTouch: true, permissions: ['microphone'],
  });
  const page = await phone.newPage();
  await locally(page);
  await page.addInitScript(() => {
    window.voiceFixtureTracks = [];
    const media = navigator.mediaDevices;
    const getUserMedia = media.getUserMedia.bind(media);
    media.getUserMedia = async options => {
      const stream = await getUserMedia(options);
      window.voiceFixtureTracks.push(...stream.getTracks());
      return stream;
    };
  });
  const pageErrors = [];
  page.on('pageerror', error => pageErrors.push(error.message));
  await page.goto(url);
  await byId(page, 'mobile-nav-item-voice').click();
  await byId(page, 'voice-provider-row-vp_stt').waitFor();
  assert.equal(await byId(page, 'voice-settings').count(), 1);
  assert.equal(await page.evaluate(() => window.voiceFixtureRequests.filter(r => r.method === 'GET' && r.path === '/api/v1/voice/profile').length), 1);
  const voiceToggle = page.getByRole('switch', { name: 'Enable voice' });
  await voiceToggle.scrollIntoViewIfNeeded();
  const hitBox = await voiceToggle.boundingBox();
  assert.ok(hitBox && hitBox.width >= 44 && hitBox.height >= 44, 'Enable voice has a full phone touch target');
  const trackBox = await voiceToggle.locator('[data-debug-id="toggle-track"]').boundingBox();
  assert.ok(trackBox && trackBox.width === 44 && trackBox.height === 24, 'The visible track stays compact');
  const tapY = hitBox.y + 2;
  assert.ok(tapY < trackBox.y, 'Tap lands above the visible track');
  await page.touchscreen.tap(hitBox.x + hitBox.width / 2, tapY);
  assert.equal(await voiceToggle.getAttribute('aria-checked'), 'false', 'One off-track tap turns voice off once');
  await voiceToggle.focus();
  await voiceToggle.press('Space');
  assert.equal(await voiceToggle.getAttribute('aria-checked'), 'true', 'Keyboard activation still turns voice on');
  const profileLanguage = byId(page, 'voice-profile-language-mode');
  assert.ok(await profileLanguage.evaluate(select => {
    const styles = getComputedStyle(select);
    const surface = document.createElement('span');
    surface.className = 'bg-surface';
    select.parentElement.append(surface);
    const expected = getComputedStyle(surface).backgroundColor;
    surface.remove();
    return styles.backgroundColor === expected && styles.backgroundColor !== getComputedStyle(select.closest('[data-debug-id="voice-profile"]')).backgroundColor;
  }), 'Voice fields use the DS Select surface token, separate from the panel');
  await byId(page, 'voice-provider-edit-vp_custom').click();
  await byId(page, 'voice-location-url').scrollIntoViewIfNeeded();
  const phoneModel = page.getByRole('combobox', { name: 'Model', exact: true });
  await phoneModel.click();
  await page.getByRole('option', { name: 'fixture-kokoro' }).click();
  const phoneVoice = page.getByRole('combobox', { name: 'Voice', exact: true });
  await phoneVoice.click();
  await page.getByRole('option', { name: 'af_heart' }).click();
  assert.match(await phoneVoice.innerText(), /af_heart/);
  assert.equal(await page.evaluate(() => window.voiceFixtureRequests.some(
    request => request.path === '/api/v1/voice/providers/vp_custom' && request.method === 'PUT')), false);
  const checkPhoneWidth = () => assertFits(page);
  assert.ok(await checkPhoneWidth(), 'voice settings and editor fit a 390px viewport');
  await byId(page, 'voice-provider-name').fill('Unsubmitted mobile draft');
  await respondToDiscard(page, false, () => byId(page, 'voice-settings-back').click());
  assert.equal(await byId(page, 'voice-provider-name').inputValue(), 'Unsubmitted mobile draft');
  await respondToDiscard(page, true, () => byId(page, 'voice-provider-editor-close').click());
  await byId(page, 'voice-provider-editor').waitFor({ state: 'detached' });

  const desktopSample = await deepgramTests(wide, 'sample', 'desktop');
  const mobileSample = await deepgramTests(page, 'sample', 'mobile');
  // Capture a full bounded WAV, never using a real microphone or engine.
  await Promise.all([captureClip(wide), captureClip(page)]);
  const desktopRecording = await deepgramTests(wide, 'recording', 'desktop');
  const mobileRecording = await deepgramTests(page, 'recording', 'mobile');
  assert.ok(!desktopRecording.equals(desktopSample), 'desktop sends the recording instead of the built-in sample');
  assert.ok(!mobileRecording.equals(mobileSample), 'mobile sends the recording instead of the built-in sample');
  await chooseValue(page, 'voice-test-stt-provider', 'vp_stt');

  // Keep coverage for a non-Deepgram provider using the same recorded clip.
  await byId(page, 'voice-test-roundtrip').click();
  await page.getByText('Round trip passed. Play the spoken transcript below.').waitFor();
  const requests = await page.evaluate(() => window.voiceFixtureRequests.filter(request => request.path.endsWith('/test')).slice(-2));
  assert.deepEqual(requests.map(request => request.path), ['/api/v1/voice/providers/vp_stt/test', '/api/v1/voice/providers/vp_tts/test']);
  const [stt, tts] = requests.map(request => JSON.parse(request.body));
  assert.equal(stt.op, 'stt');
  assert.equal(tts.text, 'Heimdall test transcript');
  const wav = Buffer.from(stt.audio_b64, 'base64');
  assert.equal(wav.toString('ascii', 0, 4), 'RIFF');
  assert.equal(wav.toString('ascii', 8, 12), 'WAVE');
  assert.ok(wav.readUInt32LE(40) > 0 && wav.readUInt32LE(40) / wav.readUInt32LE(28) <= 10);
  await page.waitForFunction(() => document.querySelector('[data-debug-id="voice-test-audio"]')?.readyState >= 2);
  assert.ok(await checkPhoneWidth(), 'voice test and preview fit a 390px viewport');
  await byId(page, 'voice-test-audio').evaluate(async audio => { await audio.play(); });
  await byId(page, 'voice-test-audio').scrollIntoViewIfNeeded();
  await page.screenshot({ path: join(VOICE_SCREENSHOT_DIR, 'voice-settings-phone.png') });
  await byId(page, 'voice-test-record').click();
  await page.getByText('Recording up to 10 seconds…').waitFor();
  await byId(page, 'voice-settings-back').click();
  await byId(page, 'mobile-nav-item-voice').waitFor();
  assert.equal(await byId(page, 'voice-settings').count(), 0);
  assert.ok(await page.evaluate(() => window.voiceFixtureTracks.length === 2 && window.voiceFixtureTracks.every(track => track.readyState === 'ended')));

  await byId(page, 'mobile-nav-item-voice').click();
  await byId(page, 'voice-provider-row-vp_stt').waitFor();
  await captureSettings(page, '390');
  assert.deepEqual(pageErrors, []);
  console.log('Chromium desktop keyboard and phone touch selectors, settings layout, fake-mic WAV, round trip, playback, microphone cleanup, and screenshots passed.');
  await checkSpeakerLock(browser, url, VOICE_SCREENSHOT_DIR, locally, assertFits);
} finally {
  await browser?.close();
  await server.close();
}
