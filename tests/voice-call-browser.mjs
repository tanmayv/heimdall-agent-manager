import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createServer } from 'vite';

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const dir = process.env.VOICE_EVIDENCE_DIR || await fs.mkdtemp(path.join(os.tmpdir(), 'voice-call-evidence-'));
await fs.mkdir(dir, { recursive: true });
const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), 'voice-call-vite-'));
const server = await createServer({ cacheDir, optimizeDeps: { entries: ['tests/fixtures/voice-call.html'] },
  server: { port: 0, host: '127.0.0.1', hmr: false }, clearScreen: false });
await server.listen();
const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
let browser;
try {
  browser = await chromium.launch({
    executablePath: process.env.CHROMIUM_EXECUTABLE, headless: true,
    args: ['--no-sandbox', '--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'],
  });
  const page = await browser.newPage({ viewport: { width: 1024, height: 700 }, permissions: ['microphone'] });
  const pageErrors = [];
  page.on('pageerror', error => { pageErrors.push(error.message); console.error(error); });
  await page.route('**/api/v1/**', async route => {
    const pathname = new URL(route.request().url()).pathname;
    const id = pathname.match(/^\/api\/v1\/chats\/chat_atlas\/messages\/(input_\d+)$/)?.[1];
    if (id) {
      const post = await page.evaluate(input => window.fixture.transcripts.find(entry => entry.id === input), id);
      return route.fulfill({ json: { data: {
        message_id: id, direction: 'user_to_agent', metadata: { voice: post.voice },
        acp_delivery: { turn_id: 'ham:fixture:' + id, launch_epoch: 'fixture' },
      } } });
    }
    const data = pathname === '/api/v1/voice/profile' ? { enabled: true, stt_provider_id: 'stt', tts_provider_id: 'tts' } : [];
    return route.fulfill({ json: { data } });
  });
  await page.goto(origin + '/tests/fixtures/voice-call.html');
  page.setDefaultTimeout(10_000);
  const q = id => page.locator('[data-debug-id="' + id + '"]:visible').first();
  const shot = name => page.screenshot({ path: path.join(dir, name + '.png'), animations: 'disabled' });
  const evaluate = (operation, arg) => page.evaluate(operation, arg);
  const wait = (operation, args) => page.waitForFunction(operation, args);
  const send = async text => {
    const composer = page.getByRole('textbox', { name: 'Message' });
    await composer.fill(text);
    await composer.press('Enter');
  };
  const count = ([event, minimum]) => window.fixture.activity.filter(e => e === event).length >= minimum;

  await q('conversation-call-btn').waitFor();
  await wait(() => document.querySelector('[data-debug-id="desktop-device"] [data-debug-id="conversation-call-btn"]')?.getAttribute('aria-disabled') === 'false');
  await q('fixture-call-header').screenshot({ path: path.join(dir, 'header-call-icon.png') });
  await q('conversation-call-btn').click();
  await q('voice-call-caption').getByText(/Waking up/).waitFor();
  await wait(() => window.fixture.captions.some(text => text.startsWith('Waking up')) &&
    window.fixture.activity.includes('desktop:playing=true'));
  assert.equal(await evaluate(() => window.fixture.activity.includes('desktop:capture.open')), false);
  await evaluate(() => window.fixture.ready('desktop'));
  await q('voice-call-caption').getByText('Ready.', { exact: true }).waitFor();
  await wait(count, ['desktop:capture.open', 1]);
  await wait(() => window.fixture.captions.includes('Ready.'));
  await q('voice-call-phase').getByText('Listening', { exact: true }).waitFor();
  await evaluate(() => window.fixture.idle());
  assert.equal(await evaluate(() => window.fixture.uplink.length), 0);
  await evaluate(() => window.fixture.speak());
  await page.getByText('The build is green.', { exact: true }).first().waitFor();
  await wait(count, ['desktop:playing=true', 3]);
  await wait(() => {
    const canvas = document.querySelector('[data-debug-id="desktop-device"] [data-debug-id="voice-playback-waveform"]');
    const ctx = canvas?.getContext('2d');
    if (!ctx) return false;
    const data = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
    for (let row = 0; row < canvas.height; row++) {
      if (Math.abs(row - canvas.height / 2) < 4) continue;
      for (let x = 0; x < canvas.width; x++) if (data[(row * canvas.width + x) * 4 + 3] > 0) return true;
    }
    return false;
  });
  await shot('conversation-call-strip');
  const stt = await evaluate(() => ({ send: window.fixture.transcripts[0], uplink: window.fixture.uplink }));
  assert.equal(stt.send.body, 'Check the build status');
  assert.equal(stt.send.voice.source, 'call');
  assert.ok(stt.send.voice.utterance_id);
  assert.equal(stt.uplink.length, 11, 'ten 32 ms pre-roll frames plus one live frame, no idle uplink');
  assert.ok(stt.uplink.every(n => n === 1541), '24 kHz, 16-bit PCM and five-byte framing');

  await send('Check the logs too');
  await page.getByText('I will check the logs.', { exact: true }).first().waitFor();
  await wait(count, ['desktop:playing=true', 4]);
  assert.equal(await evaluate(() => window.fixture.transcripts[1].voice.source), 'typed');
  await q('fixture-route-scout').click();
  await q('conversation-call-strip').waitFor({ state: 'hidden' });
  await q('voice-status-indicator').waitFor();
  await shot('call-status-on-another-conversation');
  await send('Scout, this is a normal typed message');
  await wait(() => window.fixture.transcripts.length === 3);
  assert.equal(await evaluate(() => window.fixture.transcripts[2].voice), undefined);
  await q('voice-status-return-link').click();
  await q('conversation-call-strip').waitFor();
  await q('voice-call-phase').getByText('Listening', { exact: true }).waitFor();
  assert.equal(await evaluate(() => window.fixture.activity.filter(v => v === 'desktop:capture.open').length), 1);
  assert.equal(await evaluate(() => window.fixture.activity.includes('desktop:capture.close')), false);

  const marksBefore = await evaluate(() => window.fixture.activity.filter(event => event === 'desktop:playback.mark').length);
  await evaluate(() => window.fixture.longReply());
  await send('Give me a longer answer');
  await q('voice-call-phase').getByText('Speaking', { exact: true }).waitFor();
  await wait(count, ['desktop:playback.mark', marksBefore + 1]);
  // Acoustic onset ducks synchronously. Echo / filler alone never confirms interruption.
  const ducked = await evaluate(() => {
    window.fixture.startBarge();
    window.fixture.partial('You heard this');
    window.fixture.partial('um');
    return { ducking: window.fixture.ducks.at(-1), cancelled: window.fixture.activity.includes('desktop:cancelAgent') };
  });
  assert.deepEqual(ducked, { ducking: true, cancelled: false });
  await evaluate(() => window.fixture.partial('Stop and let me continue'));
  await wait(count, ['desktop:cancelAgent', 1]);
  await q('fixture-message-reply_4').locator('[data-debug-id=voice-message-unheard]').getByText('This tail was not heard.', { exact: true }).waitFor();
  await shot('interrupted-reply');
  await evaluate(() => window.fixture.finishBarge());
  await wait(() => window.fixture.transcripts.length === 5);
  const interrupt = await evaluate(() => window.fixture.transcripts.at(-1));
  assert.equal(interrupt.voice.interrupted_reply_id, 'reply_4');
  assert.equal(interrupt.voice.heard_until, 'You heard this.'.length);
  assert.ok(await evaluate(() => window.fixture.activity.includes('desktop:barge_in')));

  for (const [index, mode] of ['thinking', 'tool', 'typed'].entries()) {
    const oldPrompt = 'Start ' + mode;
    const newPrompt = 'Interrupt ' + mode;
    const currentCount = 5 + index * 2;
    await q('voice-call-phase').getByText('Listening', { exact: true }).waitFor();
    await evaluate(() => window.fixture.quietReply());
    await send(oldPrompt);
    await q('voice-call-phase').getByText('Thinking', { exact: true }).waitFor();
    if (mode === 'tool') await evaluate(() => window.fixture.workingTool());
    const activityStart = await evaluate(() => window.fixture.activity.length);
    if (mode === 'typed') {
      await send(newPrompt);
    } else {
      await evaluate(text => {
        window.fixture.startBarge();
        window.fixture.partial(text);
      }, newPrompt);
    }
    await wait(count, ['desktop:cancelAgent', index + 2]);
    if (mode !== 'typed') await evaluate(text => window.fixture.finishBarge(text), newPrompt);
    assert.equal(await evaluate(() => window.fixture.transcripts.length), currentCount + 1,
      'the next message waits for stop acknowledgement');
    const target = mode === 'tool' ? 'ham:fixture:input_' + (currentCount + 1) : 'current';
    assert.ok(await evaluate(([name, start]) => window.fixture.activity.slice(start).includes('desktop:stop-target:' + name), [target, activityStart]));
    await evaluate(() => window.fixture.acknowledgeStop());
    await wait(count, ['desktop:post:' + newPrompt, 1]);
    const activity = await evaluate(start => window.fixture.activity.slice(start), activityStart);
    assert.equal(activity.filter(event => event === 'desktop:cancelAgent').length, 1);
    assert.ok(activity.indexOf('desktop:cancelAgent') < activity.indexOf('desktop:post:' + newPrompt));
    await q('fixture-message-reply_' + (currentCount + 1)).getByText('This entire reply was unheard.', { exact: true }).waitFor();
    assert.equal(await q('fixture-message-reply_' + (currentCount + 1)).locator('[data-debug-id="voice-message-unheard"]').getAttribute('title'), 'Not played before interruption');
  }

  // The speech POST is still pending when the user socket reports ACP
  // delivery. No busy event or assistant segment will arrive to help.
  await q('voice-call-phase').getByText('Listening', { exact: true }).waitFor();
  const heldStart = await evaluate(() => {
    window.fixture.holdDeliveryPost();
    window.fixture.startBarge();
    window.fixture.finishBarge('Start a turn with a pending receipt');
    return window.fixture.activity.length;
  });
  await wait(count, ['desktop:post:Start a turn with a pending receipt', 1]);
  const heldId = await evaluate(() => window.fixture.transcripts.at(-1).id);
  assert.equal(await evaluate(id => window.fixture.awaitsDelivery(id), heldId), true);
  await evaluate(() => window.fixture.reportDelivery());
  await wait(id => !window.fixture.awaitsDelivery(id), heldId);
  await evaluate(() => {
    window.fixture.startBarge();
    window.fixture.partial('Replace the pending prompt');
    window.fixture.finishBarge('Replace the pending prompt');
  });
  await wait(count, ['desktop:stop-target:ham:fixture:' + heldId, 1]);
  assert.equal(await evaluate(() => window.fixture.transcripts.at(-1).id), heldId);
  await evaluate(() => window.fixture.acknowledgeStop());
  await wait(count, ['desktop:post:Replace the pending prompt', 1]);
  const heldActivity = await evaluate(start => window.fixture.activity.slice(start), heldStart);
  assert.equal(heldActivity.filter(event => event === 'desktop:cancelAgent').length, 1);
  assert.equal(heldActivity.includes('desktop:post-ack:' + heldId), false);
  await q('fixture-message-reply_' + heldId.split('_')[1]).locator('[data-debug-id=voice-message-unheard]').waitFor();
  await evaluate(() => window.fixture.acknowledgePost());

  await q('fixture-device-laptop').click();
  await q('conversation-call-btn').click();
  await q('voice-conflict-dialog').waitFor();
  await q('voice-conflict-move-btn').click();
  await wait(count, ['laptop:capture.open', 1]);
  assert.equal(await evaluate(() => window.fixture.activeDevice()), 'laptop');
  const activity = await evaluate(() => window.fixture.activity);
  assert.ok(activity.indexOf('desktop:capture.close') < activity.indexOf('laptop:capture.open'));
  await q('voice-call-mute-btn').click();
  await q('voice-call-mute-btn').getByText('Unmute', { exact: true }).waitFor();
  await q('voice-call-hangup-btn').click();
  await wait(count, ['laptop:capture.close', 1]);
  await q('voice-status-indicator').waitFor({ state: 'hidden' });
  await wait(() => window.fixture.activeDevice() === undefined);

  const silero = await evaluate(() => window.fixture.probeSilero());
  assert.equal(silero, true);
  const opus = await evaluate(() => window.fixture.probeOpus());
  if (opus) assert.ok(opus.pages > 3 && Math.abs(opus.seconds - 0.384) < 0.025, 'native Ogg/Opus matches source duration');
  assert.deepEqual(pageErrors, []);
  const result = { pass: true, scenarios: ['wake/type/speak/navigation/hangup', 'barge-in/echo/heard position', 'thinking/tool/typed stop-before-send', 'early delivery despite held POST', 'two-device handoff', 'local Silero audio graph'],
    opus, screenshots: 4, out: dir };
  await fs.writeFile(path.join(dir, 'results.json'), JSON.stringify(result, null, 2));
  console.log(JSON.stringify(result));
} finally {
  await browser?.close();
  await server.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}
