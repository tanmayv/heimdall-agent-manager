import assert from 'node:assert/strict';
import { join } from 'node:path';

const byId = (page, id) => page.locator('[data-debug-id="' + id + '"]');

async function useFixtureMicrophone(page) {
  await page.addInitScript(() => {
    window.speakerFixtureClip = 'enrollment';
    window.speakerFixtureTracks = [];
    navigator.mediaDevices.getUserMedia = async () => {
      const response = await fetch('/tests/fixtures/speakers/' + window.speakerFixtureClip + '.flac');
      const audio = await response.arrayBuffer();
      const context = new AudioContext();
      const source = context.createBufferSource();
      source.buffer = await context.decodeAudioData(audio);
      source.loop = true;
      const output = context.createMediaStreamDestination();
      source.connect(output);
      source.start();
      await context.resume();
      const [track] = output.stream.getAudioTracks();
      const stop = track.stop.bind(track);
      track.stop = () => {
        if (track.readyState === 'ended') return;
        stop();
        source.stop();
        void context.close();
      };
      window.speakerFixtureTracks.push(track);
      return output.stream;
    };
  });
}

export async function checkSpeakerLock(browser, url, screenshotDir, restrictToLoopback, assertFits) {
  const desktop = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
  const phone = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true });
  const errors = [];
  try {
    for (const page of [desktop, phone]) {
      page.on('pageerror', error => errors.push(error.message));
      await restrictToLoopback(page);
      await useFixtureMicrophone(page);
    }
    await Promise.all([
      desktop.goto(url + '#/settings/voice'),
      phone.goto(url).then(() => byId(phone, 'mobile-nav-item-voice').click()),
    ]);
    const screenshot = async (page, name) => {
      assert.ok(await assertFits(page), name + ' fits within the settings viewport');
      await byId(page, 'speaker-lock').screenshot({ path: join(screenshotDir, name + '.png') });
    };
    const expectClosed = page => page.waitForFunction(() =>
      window.speakerFixtureTracks.length > 0 && window.speakerFixtureTracks.every(track => track.readyState === 'ended'));
    const start = async page => {
      await byId(page, 'speaker-lock-record').click();
      await byId(page, 'speaker-lock-stop').waitFor();
    };
    const scoreFor = async (clip, expected) => {
      await desktop.evaluate(clip => { window.speakerFixtureClip = clip; }, clip);
      await start(desktop);
      const result = byId(desktop, 'speaker-lock-score');
      await result.or(byId(desktop, 'speaker-lock-recorder').getByRole('alert')).waitFor();
      assert.equal(await result.count(), 1, await byId(desktop, 'speaker-lock-recorder').innerText());
      const shown = await result.innerText();
      assert.match(shown, new RegExp('^' + expected + '\\. Score -?\\d+\\.\\d{3} against a threshold of 0\\.650'));
      console.log('Speaker lock synthetic ' + clip + ': ' + shown);
      await expectClosed(desktop);
    };
    const mobileFlow = async () => {
      await byId(phone, 'speaker-lock-enroll').click();
      await start(phone);
      await phone.waitForFunction(() => {
        const panel = document.querySelector('[data-debug-id="speaker-lock"]');
        const seconds = Number(panel?.querySelector('[data-debug-id="speaker-lock-seconds"]')?.dataset.seconds ?? 0);
        const level = Number(panel?.querySelector('[role="progressbar"][aria-label="Mic level"]')?.getAttribute('aria-valuenow') ?? 0);
        return seconds >= 2 && level > 0;
      });
      await screenshot(phone, 'speaker-lock-mobile-enrollment');
      await byId(phone, 'voice-settings-back').click();
      await byId(phone, 'mobile-nav-item-voice').waitFor();
      await expectClosed(phone);
    };
    const desktopFlow = async () => {
      const toggle = desktop.getByRole('switch', { name: 'Speaker lock' });
      await toggle.waitFor();
      assert.ok(await toggle.isDisabled());
      assert.equal(await toggle.getAttribute('aria-checked'), 'false');
      await byId(desktop, 'speaker-lock-enroll').click();
      await start(desktop);
      assert.ok(await byId(desktop, 'voice-profile-save').isDisabled(), 'cannot save mid-recording');
      await byId(desktop, 'speaker-lock-stop').click();
      await desktop.getByRole('alert').filter({ hasText: /at least 25 seconds/ }).waitFor();
      await expectClosed(desktop);
      assert.ok(await toggle.isDisabled());
      await start(desktop);
      const test = byId(desktop, 'speaker-lock-test');
      const error = byId(desktop, 'speaker-lock-recorder').getByRole('alert');
      await test.or(error).waitFor({ timeout: 50_000 });
      assert.equal(await error.count(), 0, await byId(desktop, 'speaker-lock').innerText());
      await expectClosed(desktop);
      assert.match(await byId(desktop, 'speaker-lock-status').innerText(), /Enrolled on.*\(30 s\)/);
      assert.equal(await toggle.getAttribute('aria-checked'), 'false', 'enrollment does not opt in');
      await toggle.focus();
      await toggle.press('Space');
      assert.equal(await toggle.getAttribute('aria-checked'), 'true');
      await byId(desktop, 'voice-profile-save').click();
      await desktop.getByText('Profile saved.', { exact: true }).waitFor();
      const writes = await desktop.evaluate(() => window.voiceFixtureRequests.filter(r => r.method !== 'GET'));
      assert.deepEqual(writes.map(r => [r.method, r.path]), [['PUT', '/api/v1/voice/profile']]);
      const saved = JSON.parse(writes[0].body).speaker_lock;
      assert.deepEqual(Object.keys(saved).sort(), ['dim', 'embedding', 'enabled', 'enrolled_at', 'model', 'seconds', 'threshold']);
      assert.equal(saved.embedding.length, 512);
      assert.equal(saved.seconds, 30);
      assert.equal(saved.enabled, true);
      assert.equal(saved.threshold, 0.65);

      await byId(desktop, 'speaker-lock-enroll').click();
      await start(desktop);
      await byId(desktop, 'speaker-lock-stop').click();
      await desktop.getByRole('alert').filter({ hasText: /at least 25 seconds/ }).waitFor();
      await byId(desktop, 'speaker-lock-recorder').getByRole('button', { name: 'Close', exact: true }).click();
      assert.match(await byId(desktop, 'speaker-lock-status').innerText(), /Enrolled on.*\(30 s\)/);
      await byId(desktop, 'speaker-lock-test').click();
      await scoreFor('same', 'Match');
      await screenshot(desktop, 'speaker-lock-desktop-match');
      await scoreFor('different', 'No match');
      await byId(desktop, 'speaker-lock-recorder').getByRole('button', { name: 'Close', exact: true }).click();

      await desktop.evaluate(() => { window.speakerFixtureClip = 'enrollment'; });
      await byId(desktop, 'speaker-lock-enroll').click();
      await start(desktop);
      await desktop.waitForFunction(() =>
        Number(document.querySelector('[data-debug-id="speaker-lock"] [data-debug-id="speaker-lock-seconds"]')?.dataset.seconds ?? 0) >= 25);
      await byId(desktop, 'speaker-lock-stop').click();
      await test.or(error).waitFor();
      assert.equal(await error.count(), 0, await byId(desktop, 'speaker-lock').innerText());
      await expectClosed(desktop);
      assert.equal(await toggle.getAttribute('aria-checked'), 'true');
      await byId(desktop, 'voice-profile-save').click();
      await desktop.getByText('Profile saved.', { exact: true }).waitFor();
      const replacement = await desktop.evaluate(() =>
        JSON.parse(window.voiceFixtureRequests.findLast(r => r.method === 'PUT').body).speaker_lock);
      assert.ok(replacement.enrolled_at > saved.enrolled_at && replacement.seconds >= 25 && replacement.seconds < 30);
    };
    const results = await Promise.allSettled([desktopFlow(), mobileFlow()]);
    for (const result of results) if (result.status === 'rejected') throw result.reason;
    assert.deepEqual(errors, []);
    console.log('Speaker lock Chromium enrollment, short/re-record rejection, fixture scores, and phone microphone cleanup passed.');
  } finally {
    await Promise.all([desktop.close(), phone.close()]);
  }
}
