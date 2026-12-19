import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createServer } from 'vite';
import { assertCallButton } from './helpers/voiceCallButtons.mjs';

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const width = Number(process.env.VOICE_VIEWPORT_WIDTH ?? 1024);
const compact = width < 768;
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
  const page = await browser.newPage({ viewport: { width, height: compact ? 844 : 900 }, deviceScaleFactor: 2, permissions: ['microphone'] });
  const pageErrors = [];
  page.on('pageerror', error => { pageErrors.push(error.message); console.error(error); });
  // Serve the UI and speech fixtures locally, without fetching fonts or
  // any other external assets from the test browser.
  await page.route(url => url.origin !== origin, route => route.abort());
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
  await page.route('**/*', route => new URL(route.request().url()).origin === origin ? route.fallback() : route.abort());
  await page.goto(origin + '/tests/fixtures/voice-call.html' + (compact ? '?layout=compact' : ''));
  page.setDefaultTimeout(10_000);
  const q = id => page.locator('[data-debug-id="' + id + '"]:visible').first();
  const shot = name => page.screenshot({ path: path.join(dir, name + '.png'), animations: 'disabled',
    style: '[data-debug-id=fixture-device-switcher] { display: none !important; }' });
  const fits = async (id, targets = 'button,a') => {
    const overflow = await q(id).evaluate((surface, targets) => {
      const surfaceRect = surface.getBoundingClientRect();
      const root = document.documentElement;
      return [surface, ...surface.querySelectorAll(targets)].filter(el => {
        const box = el.getBoundingClientRect();
        return box.width > 0 && (box.left < Math.max(0, surfaceRect.left - 1) ||
          box.right > Math.min(root.clientWidth + 1, surfaceRect.right + 1) ||
          el.scrollWidth > el.clientWidth + 1);
      }).map(el => el.dataset.debugId || el.tagName);
    }, targets);
    assert.deepEqual(overflow, [], id + ' fits at ' + width + 'px');
  };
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
  await fits('fixture-call-header');
  if (compact) {
    const callButton = await q('conversation-call-btn').boundingBox();
    assert.ok(callButton.width >= 44 && callButton.height >= 44, 'The phone icon is a full touch target');
  }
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
  await page.context().grantPermissions(['clipboard-read'], { origin });
  await q('voice-call-options-btn').click();
  await q('voice-copy-diagnostics').click();
  await q('conversation-call-strip').getByText('Voice diagnostics copied', { exact: true }).waitFor();
  assert.match(await evaluate(() => navigator.clipboard.readText()), /call[.]phase .*"to":"listening"/);
  // Voice-command hints now appear only now and then, in the waveform's place.
  await q('voice-call-command-hint').waitFor({ state: 'attached' });
  await fits('conversation-call-strip', 'button');
  const idleWaveform = () => q('voice-playback-waveform').evaluate(canvas => {
    const context = canvas.getContext('2d');
    const { width, height } = canvas;
    if (!width || !height) return false;
    const pixels = context.getImageData(0, 0, width, height).data;
    const y = Math.floor(height / 2);
    const alpha = (x, row) => pixels[(row * width + x) * 4 + 3];
    return alpha(0, y) > 0 && alpha(width - 1, y) > 0 &&
      !pixels.some((value, index) => index % 4 === 3 && value > 0 &&
        Math.abs(Math.floor(index / (width * 4)) + 0.5 - height / 2) > devicePixelRatio);
  });
  for (const width of [390, 768, 1280, 1440, 1920]) {
    await page.setViewportSize({ width, height: 700 });
    await wait(() => {
      const canvas = document.querySelector('[data-debug-id="voice-playback-waveform"]');
      const { width, height } = canvas.getBoundingClientRect();
      return canvas.width === Math.round(width * devicePixelRatio) &&
        canvas.height === Math.round(height * devicePixelRatio);
    });
    const edges = await q('conversation-call-strip').evaluate(strip => {
      const bounds = node => {
        const { left, right, width, height } = node.getBoundingClientRect();
        return { left, right, width, height };
      };
      const find = (root, id) => root.querySelector('[data-debug-id="' + id + '"]');
      const canvas = find(strip, 'voice-playback-waveform');
      const phase = find(strip, 'voice-call-phase');
      const mute = find(strip, 'voice-call-mute-btn');
      return {
        strip: bounds(strip), composer: bounds(find(strip.parentElement, 'fixture-composer-card')),
        wave: bounds(canvas), phase: bounds(phase.parentElement), mute: bounds(mute),
        gap: parseFloat(getComputedStyle(canvas.parentElement).columnGap),
        backing: [canvas.width, canvas.height], dpr: devicePixelRatio,
      };
    });
    assert.equal(edges.strip.left, edges.composer.left, 'left edge at ' + width);
    assert.equal(edges.strip.right, edges.composer.right, 'right edge at ' + width);
    assert.equal(edges.wave.left, edges.phase.right + edges.gap, 'trace starts after the label');
    assert.equal(edges.mute.left - edges.wave.right, 8, 'trace ends 8 CSS pixels before Mute');
    assert.ok(edges.wave.width > 0);
    assert.deepEqual(edges.backing, [Math.round(edges.wave.width * edges.dpr), Math.round(edges.wave.height * edges.dpr)]);
    assert.ok(await idleWaveform(), 'flat line fills the backing store and stays centered');
    await q('fixture-composer-dock').screenshot({
      path: path.join(dir, 'call-strip-' + width + '.png'),
      style: '[data-debug-id="fixture-device-switcher"] { visibility: hidden }',
    });
    if (width === 1440) {
      const hitAreas = {};
      for (const surface of ['call', 'status']) {
        for (const [action, label] of [['mute', 'Mute speech to agent (voice commands stay on)'], ['hangup', 'Hang up']]) {
          const id = `voice-${surface}-${action}-btn`;
          hitAreas[id] = await assertCallButton(page, id, label, 36);
        }
      }
      await page.screenshot({ path: path.join(dir, 'call-controls-1440.png'), scale: 'css',
        style: '[data-debug-id="fixture-device-switcher"] { visibility: hidden }' });
      console.log(JSON.stringify({ viewport: width, hitAreas }));
    }
    console.log(JSON.stringify({ viewport: width, left: edges.strip.left, right: edges.strip.right,
      waveform: edges.wave.width, backing: edges.backing, dpr: edges.dpr }));
  }
  const mute = q('voice-call-mute-btn');
  const muteGlyph = () => mute.locator('svg').innerHTML();
  const unmutedGlyph = await muteGlyph();
  const unmutedWidth = await q('voice-playback-waveform').evaluate(canvas => canvas.width);
  await q('voice-status-return-link').focus();
  await page.keyboard.press('Tab');
  const statusMute = q('voice-status-mute-btn');
  assert.equal(await statusMute.evaluate(node => node === document.activeElement && node.matches(':focus-visible')), true);
  await page.keyboard.press('Space');
  await page.waitForFunction(() => document.querySelector('[data-debug-id="voice-call-mute-btn"]')
    ?.getAttribute('aria-pressed') === 'true');
  assert.equal(await statusMute.getAttribute('aria-pressed'), 'true');
  assert.notEqual(await muteGlyph(), unmutedGlyph, 'muted state changes the glyph');
  assert.equal(await q('voice-playback-waveform').evaluate(canvas => canvas.width), unmutedWidth,
    'muting does not shift the waveform');
  assert.ok(await idleWaveform(), 'flat line remains centered after mute');
  await mute.click();
  await page.setViewportSize({ width, height: compact ? 844 : 900 });
  await evaluate(() => window.fixture.idle());
  assert.equal(await evaluate(() => window.fixture.uplink.length), 0);
  const transcript = q('voice-transcript-caption');
  await evaluate(() => { window.fixture.startBarge(); window.fixture.partial('Interim only', 'snapshot'); });
  await transcript.getByText('Interim only', { exact: true }).waitFor();
  await evaluate(() => window.fixture.partial('Different interim words', 'snapshot'));
  await transcript.getByText('Different interim words', { exact: true }).waitFor();
  assert.equal(await transcript.getByText('Interim only', { exact: true }).count(), 0);
  await evaluate(() => window.fixture.partial('', 'snapshot'));
  await transcript.waitFor({ state: 'hidden' });
  assert.equal(await evaluate(() => window.fixture.transcripts.length), 0, 'preview never enters the message sender');
  await page.setViewportSize({ width: 320, height: 760 });
  await evaluate(() => window.fixture.partial('A'.repeat(120), 'snapshot'));
  await transcript.getByText('A'.repeat(120), { exact: true }).waitFor();
  assert.ok(await transcript.evaluate(node => node.scrollWidth <= node.clientWidth), 'long preview wraps at phone width');
  await page.setViewportSize({ width, height: compact ? 844 : 900 });
  // Waking and Ready can share one playback interval. Check that each reply
  // begins playback relative to its own boundary, not the status cue count.
  const playbackStarts = () => evaluate(() => window.fixture.activity.filter(event => event === 'desktop:playing=true').length);
  const voiceReplyBaseline = await playbackStarts();
  await evaluate(() => window.fixture.finishBarge('Check the build status'));
  await transcript.getByText('Check the build status', { exact: true }).waitFor();
  await transcript.getByRole('status').getByText('Sent', { exact: true }).waitFor();
  await page.getByText('The build is green.', { exact: true }).first().waitFor();
  await wait(count, ['desktop:playing=true', voiceReplyBaseline + 1]);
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
  await fits('conversation-call-strip', 'button,canvas');
  await fits('voice-status-indicator');
  if (compact) {
    for (const id of ['voice-call-mute-btn', 'voice-call-hangup-btn', 'voice-status-return-link', 'voice-status-mute-btn', 'voice-status-hangup-btn']) {
      const box = await q(id).boundingBox();
      assert.ok(box.width >= 44 && box.height >= 44, id + ' remains a full touch target');
    }
  }
  await shot('conversation-call-strip');
  const stt = await evaluate(() => ({ send: window.fixture.transcripts[0], uplink: window.fixture.uplink }));
  assert.equal(stt.send.body, 'Check the build status');
  assert.equal(stt.send.voice.source, 'call');
  assert.ok(stt.send.voice.utterance_id);
  assert.equal(stt.uplink.length, 11, 'ten 32 ms pre-roll frames plus one live frame, no idle uplink');
  assert.ok(stt.uplink.every(n => n === 1541), '24 kHz, 16-bit PCM and five-byte framing');

  await q('voice-call-phase').getByText('Listening', { exact: true }).waitFor();
  await evaluate(() => { window.fixture.startBarge(); window.fixture.partial('Book a'); });
  await transcript.getByText('Book a', { exact: true }).waitFor();
  await evaluate(() => window.fixture.partial(' table'));
  await transcript.getByText('Book a table', { exact: true }).waitFor();
  await evaluate(() => window.fixture.discardSpeech());
  await transcript.getByText('Not sent: no speech', { exact: true }).waitFor();
  await evaluate(() => { window.fixture.startBarge(); window.fixture.partial('A new utterance'); });
  await transcript.getByText('A new utterance', { exact: true }).waitFor();
  await evaluate(() => window.fixture.discardSpeech());
  await transcript.getByText('Not sent: no speech', { exact: true }).waitFor();
  assert.equal(await evaluate(() => window.fixture.transcripts.length), 1);

  const typedReplyBaseline = await playbackStarts();
  await send('Check the logs too');
  await page.getByText('I will check the logs.', { exact: true }).first().waitFor();
  await wait(count, ['desktop:playing=true', typedReplyBaseline + 1]);
  assert.equal(await evaluate(() => window.fixture.transcripts[1].voice.source), 'typed');
  await q('fixture-route-scout').click();
  await q('conversation-call-strip').waitFor({ state: 'hidden' });
  await q('voice-status-indicator').waitFor();
  await fits('shell-status-bar');
  await shot('call-status-on-another-conversation');
  await send('Scout, this is a normal typed message');
  await wait(() => window.fixture.transcripts.length === 3);
  assert.equal(await evaluate(() => window.fixture.transcripts[2].voice), undefined);
  await q('voice-status-return-link').click();
  await q('conversation-call-strip').waitFor();
  await q('voice-call-phase').getByText('Listening', { exact: true }).waitFor();
  assert.equal(await evaluate(() => window.fixture.activity.filter(v => v === 'desktop:capture.open').length), 1);
  assert.equal(await evaluate(() => window.fixture.activity.includes('desktop:capture.close')), false);

  await evaluate(() => window.fixture.longReply(true));
  await send('Give me a longer answer');
  await wait(() => window.fixture.tailHeld());
  const pendingText = text => wait(expected => [...(CSS.highlights.get('voice-reply-pending') ?? [])]
    .map(range => range.toString()).join('').replace(/\s+/g, '') === expected.replace(/\s+/g, ''), text);
  await pendingText('You heard this. This tail was not heard.');
  const progress = await q('fixture-message-reply_4').locator('.markdown').evaluate(body => {
    const pending = [...CSS.highlights.get('voice-reply-pending')];
    const code = body.querySelector('pre code');
    return {
      withinMessage: pending.every(range => body.contains(range.startContainer) && body.contains(range.endContainer)),
      dimmed: pending.every(range => {
        const element = range.startContainer.parentElement;
        return getComputedStyle(element, '::highlight(voice-reply-pending)').color !== getComputedStyle(element).color;
      }),
      code: code?.textContent.trim(),
      codeUntouched: pending.every(range => !range.intersectsNode(code)),
      secondChunkHeld: window.fixture.tailHeld(),
    };
  });
  assert.deepEqual(progress, { withinMessage: true, dimmed: true, code: 'private-command',
    codeUntouched: true, secondChunkHeld: true });
  await evaluate(() => window.fixture.finishHeldPrefix());
  await wait(() => window.fixture.heldPrefixDrained());
  await pendingText('This tail was not heard.');
  assert.equal(await evaluate(() => window.fixture.tailHeld()), true, 'later prose stays dim without any of its PCM');
  await evaluate(() => window.fixture.playHeldTail());
  await pendingText('This tail was not heard.');
  assert.doesNotMatch(await q('conversation-call-strip').textContent(), /You heard this|This tail was not heard/);
  await fits('conversation-call-strip');
  // Acoustic onset ducks synchronously. Echo / filler alone never confirms interruption.
  const ducked = await evaluate(() => {
    const cancelled = () => window.fixture.activity.includes('desktop:cancelAgent');
    const before = cancelled();
    window.fixture.startBarge();
    window.fixture.partial('You heard');
    const prefix = cancelled();
    window.fixture.partial(' this.');
    const echo = cancelled();
    window.fixture.partial(' um');
    return { ducking: window.fixture.ducks.at(-1), before, prefix, echo, cancelled: cancelled() };
  });
  assert.deepEqual(ducked, { ducking: true, before: false, prefix: false, echo: false, cancelled: false });
  await transcript.waitFor({ state: 'hidden' });
  await evaluate(() => window.fixture.partial('You heard this. Stop and let me', 'snapshot'));
  await transcript.getByText('Stop and let me', { exact: true }).waitFor();
  assert.equal(await evaluate(() => window.fixture.activity.includes('desktop:cancelAgent')), false,
    'an advisory snapshot must not cancel the active turn');
  await evaluate(() => window.fixture.partial('You heard this.', 'snapshot'));
  await transcript.waitFor({ state: 'hidden' });
  await evaluate(() => window.fixture.finishBarge('You heard this.'));
  await transcript.getByText('Not sent: filtered as echo', { exact: true }).waitFor();
  assert.equal(await evaluate(() => window.fixture.transcripts.length), 4);
  await evaluate(() => { window.fixture.startBarge(); window.fixture.discardSpeech(); });
  await transcript.getByText('Not sent: no speech', { exact: true }).waitFor();
  assert.equal(await evaluate(() => window.fixture.transcripts.length), 4);
  await evaluate(() => {
    window.fixture.startBarge();
    window.fixture.partial('You heard');
    window.fixture.partial(' this. Stop and let');
  });
  await transcript.getByText('Stop and let', { exact: true }).waitFor();
  await evaluate(() => {
    window.fixture.partial(' me continue');
  });
  await transcript.getByText('Stop and let me continue', { exact: true }).waitFor();
  await wait(count, ['desktop:cancelAgent', 1]);
  await q('fixture-message-reply_4').locator('[data-debug-id=voice-message-unheard]').getByText(/This tail was not heard[.]/).waitFor();
  assert.equal(await evaluate(() => CSS.highlights.has('voice-reply-pending')), false);
  await shot('interrupted-reply');
  await evaluate(() => window.fixture.finishBarge('You heard this. Stop and let me continue'));
  await wait(() => window.fixture.transcripts.length === 5);
  await transcript.getByText('Stop and let me continue', { exact: true }).waitFor();
  await transcript.getByRole('status').getByText('Sent', { exact: true }).waitFor();
  const interrupt = await evaluate(() => window.fixture.transcripts.at(-1));
  assert.equal(interrupt.body, 'Stop and let me continue');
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
  await q('fixture-route-scout').click();
  await q('conversation-call-btn').click();
  await assertCallButton(page, 'voice-conflict-replace-btn', 'End it and start new', compact ? 44 : 36);
  await fits('voice-conflict-dialog');
  await q('voice-conflict-cancel-btn').click();
  await q('fixture-route-atlas').click();
  await q('conversation-call-btn').click();
  await q('voice-conflict-dialog').waitFor();
  await fits('voice-conflict-dialog');
  await shot('move-call-prompt');
  await assertCallButton(page, 'voice-conflict-cancel-btn', 'Cancel', compact ? 44 : 36);
  await assertCallButton(page, 'voice-conflict-move-btn', 'Move call here', compact ? 44 : 36);
  await q('voice-conflict-move-btn').click();
  await wait(count, ['laptop:capture.open', 1]);
  assert.equal(await evaluate(() => window.fixture.activeDevice()), 'laptop');
  const activity = await evaluate(() => window.fixture.activity);
  assert.ok(activity.indexOf('desktop:capture.close') < activity.indexOf('laptop:capture.open'));
  await q('voice-call-recipient').getByText('Call with Atlas', { exact: true }).waitFor();

  // A different agent must get the mic and reply stream without changing
  // the local mute preference. Navigating by itself does not move the call.
  await q('voice-call-mute-btn').click();
  assert.equal(await q('voice-call-mute-btn').getAttribute('aria-pressed'), 'true');
  await q('fixture-route-scout').click();
  await q('voice-call-recipient').waitFor({ state: 'hidden' });
  await q('voice-status-return-link').getByText('Atlas', { exact: true }).waitFor();
  await q('conversation-call-btn').click();
  await assertCallButton(page, 'voice-conflict-move-btn', 'Move call to Scout', compact ? 44 : 36);
  await q('voice-conflict-move-btn').click();
  await wait(count, ['laptop:capture.open', 2]);
  await wait(count, ['laptop:capture.close', 1]);
  await q('voice-call-recipient').getByText('Call with Scout', { exact: true }).waitFor();
  await fits('conversation-call-strip');
  await q('voice-status-return-link').getByText('Scout', { exact: true }).waitFor();
  assert.equal(await q('voice-call-mute-btn').getAttribute('aria-pressed'), 'true');
  const beforeSpeech = await evaluate(() => {
    const before = { posts: window.fixture.transcripts.length, events: window.fixture.activity.length };
    window.fixture.speak();
    return before;
  });
  const mutedSpeech = await evaluate(({ posts, events }) => ({
    posts: window.fixture.transcripts.length - posts,
    speechStarts: window.fixture.activity.slice(events).filter(event => event.endsWith(':speech.start')),
  }), beforeSpeech);
  assert.deepEqual(mutedSpeech, { posts: 0, speechStarts: ['laptop:speech.start'] });
  await q('voice-call-mute-btn').click();
  assert.equal(await q('voice-call-mute-btn').getAttribute('aria-pressed'), 'false');
  await evaluate(() => {
    window.fixture.startBarge();
    window.fixture.finishBarge('Scout, please note the handoff');
  });
  await wait(count, ['laptop:tts:inst_scout:Scout has your update.', 1]);
  await q('voice-call-phase').getByText('Listening', { exact: true }).waitFor();
  const movedPosts = await evaluate(start => window.fixture.transcripts.slice(start), beforeSpeech.posts);
  assert.deepEqual(movedPosts.map(({ device, conversationId, body }) => ({ device, conversationId, body })), [
    { device: 'laptop', conversationId: 'chat_scout', body: 'Scout, please note the handoff' },
  ]);
  await q('fixture-route-atlas').click();
  await q('voice-call-recipient').waitFor({ state: 'hidden' });
  await q('fixture-route-scout').click();

  const beforeCommands = await evaluate(() => window.fixture.transcripts.length);
  const speakCommand = text => evaluate(text => {
    window.fixture.startBarge();
    window.fixture.finishBarge(text);
  }, text);
  await speakCommand('Computer mute.');
  await transcript.getByRole('status').getByText('Muted', { exact: true }).waitFor();
  assert.equal(await q('voice-call-mute-btn').getAttribute('aria-pressed'), 'true');
  assert.equal(await q('voice-status-mute-btn').getAttribute('aria-pressed'), 'true');
  await speakCommand('Computer, un mute.');
  await transcript.getByRole('status').getByText('Unmuted', { exact: true }).waitFor();
  assert.equal(await q('voice-call-mute-btn').getAttribute('aria-pressed'), 'false');
  assert.equal(await q('voice-status-mute-btn').getAttribute('aria-pressed'), 'false');
  await speakCommand('Computer, end call.');
  await wait(count, ['laptop:capture.close', 2]);
  await q('voice-status-indicator').waitFor({ state: 'hidden' });
  await wait(() => window.fixture.activeDevice() === undefined);
  assert.equal(await evaluate(() => window.fixture.transcripts.length), beforeCommands, 'commands never enter the message sender');

  // REQ-VOICE-LOCK-2/3: Speaker lock rejections and an unusable enrollment are visible in the call strip.
  const notice = q('voice-speaker-lock-notice');
  const posts = () => evaluate(() => window.fixture.transcripts.length);
  const speakLocked = async match => {
    const before = await evaluate(() => window.fixture.speakerChecks());
    await evaluate(match => { window.fixture.speakerMatch(match); window.fixture.speakLong(); }, match);
    await wait(before => window.fixture.speakerChecks() > before, before);
  };
  const lockedCall = async lock => {
    await evaluate(lock => { void window.fixture.startSpeakerLockCall(lock); }, lock);
    await q('voice-call-recipient').getByText('Call with Scout', { exact: true }).waitFor();
    await q('voice-call-phase').getByText('Listening', { exact: true }).waitFor();
  };
  const hangUp = async () => {
    await q('voice-call-hangup-btn').click();
    await wait(() => window.fixture.activeDevice() === undefined);
  };
  await lockedCall('valid');
  assert.equal(await notice.count(), 0, 'a usable enrollment shows no Speaker lock caption');
  const lockedPosts = await posts();
  await speakLocked(false);
  await notice.waitFor();
  assert.equal(await notice.getAttribute('data-kind'), 'rejected');
  await q('voice-speaker-lock-text').getByText('Speaker lock didn’t recognise your voice, so that wasn’t sent.').waitFor();
  assert.equal(await posts(), lockedPosts, 'the rejected utterance is not sent');
  assert.match(await evaluate(() => window.fixture.laptopDiagnostics()), /speaker[.]decision \{[^\n]*"result":"rejected","reason":"below threshold","score":0,"threshold":0[.]65/);
  assert.equal(await q('voice-speaker-lock-reenroll').getAttribute('href'), '#/settings/voice?section=speaker-lock');
  for (const id of ['voice-speaker-lock-reenroll', 'voice-speaker-lock-off']) {
    const box = await q(id).boundingBox();
    assert.ok(box.height >= (compact ? 44 : 24), id + ' hit target: ' + JSON.stringify(box));
  }
  assert.equal((await q('voice-speaker-lock-off').textContent()).trim(), 'Turn off for this call');
  await fits('conversation-call-strip', 'button,a');
  await q('fixture-composer-dock').screenshot({ path: path.join(dir, 'speaker-lock-hint.png'),
    style: '[data-debug-id="fixture-device-switcher"] { visibility: hidden }' });
  // Re-enroll is a real link to Settings > Voice; come back to the call afterwards.
  await q('voice-speaker-lock-reenroll').click();
  await wait(() => location.hash === '#/settings/voice?section=speaker-lock');
  await q('fixture-route-scout').click();
  // An accepted utterance clears the hint and is sent.
  await speakLocked(true);
  await notice.waitFor({ state: 'hidden' });
  await wait(count => window.fixture.transcripts.length === count + 1, lockedPosts);
  await q('voice-call-phase').getByText('Listening', { exact: true }).waitFor();
  // Rate limit: another rejection inside 10 s does not bring the hint back.
  await speakLocked(false);
  await page.waitForTimeout(200);
  assert.equal(await notice.count(), 0, 'at most one hint per 10 s');
  await hangUp();

  // Turn off for this call: later speech is sent without a speaker check.
  await lockedCall('valid');
  await speakLocked(false);
  await notice.waitFor();
  await q('voice-speaker-lock-off').click();
  await notice.waitFor({ state: 'hidden' });
  const checksBefore = await evaluate(() => window.fixture.speakerChecks());
  const offPosts = await posts();
  await evaluate(() => window.fixture.speakLong());
  await wait(count => window.fixture.transcripts.length === count + 1, offPosts);
  assert.equal(await evaluate(() => window.fixture.speakerChecks()), checksBefore);
  await hangUp();

  // An unusable enrollment warns at call start and the call runs unlocked.
  await lockedCall('unusable');
  await notice.waitFor();
  assert.equal(await notice.getAttribute('data-kind'), 'unusable');
  await q('voice-speaker-lock-text').getByText('Speaker lock is off for this call: no voice is enrolled. Re-enroll to use it again.').waitFor();
  await fits('conversation-call-strip', 'button,a');
  await q('fixture-composer-dock').screenshot({ path: path.join(dir, 'speaker-lock-unusable.png'),
    style: '[data-debug-id="fixture-device-switcher"] { visibility: hidden }' });
  const unusablePosts = await posts();
  const unusableChecks = await evaluate(() => window.fixture.speakerChecks());
  await evaluate(() => window.fixture.speakLong());
  await wait(count => window.fixture.transcripts.length === count + 1, unusablePosts);
  assert.equal(await evaluate(() => window.fixture.speakerChecks()), unusableChecks, 'speech is sent unlocked');
  assert.match(await evaluate(() => window.fixture.laptopDiagnostics()), /WARN speaker[.]enrollment_unusable \{[^\n]*"reason":"missing embedding","fallback":"unlocked"/);
  await q('voice-speaker-lock-dismiss').click();
  await notice.waitFor({ state: 'hidden' });
  await hangUp();

  const silero = await evaluate(() => window.fixture.probeSilero());
  assert.equal(silero, true, 'the playback reference worklet feeds the local Silero capture graph');
  const opus = await evaluate(() => window.fixture.probeOpus());
  if (opus) assert.ok(opus.pages > 3 && Math.abs(opus.seconds - 0.384) < 0.025, 'native Ogg/Opus matches source duration');
  assert.deepEqual(pageErrors, []);
  const result = { pass: true, scenarios: ['wake/type/speak/navigation/hangup', 'live caption/filter/send/discard', 'spoken mute/unmute/hangup', 'barge-in/echo/heard position', 'thinking/tool/typed stop-before-send', 'early delivery despite held POST', 'composer alignment at five widths', 'two-device handoff', 'same-device agent move, mute and routed replies', 'speaker lock hint/re-enroll/turn off/unusable fallback', 'local Silero audio graph'],
    opus, width, screenshots: 13, out: dir };
  await fs.writeFile(path.join(dir, 'results.json'), JSON.stringify(result, null, 2));
  console.log(JSON.stringify(result));
} finally {
  await browser?.close();
  await server.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}
