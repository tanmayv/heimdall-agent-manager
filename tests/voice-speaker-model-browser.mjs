import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { build, preview } from 'vite';

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const outDir = await mkdtemp(join(tmpdir(), 'heimdall-speaker-model-'));
let server, browser;
try {
  await build({ logLevel: 'error', build: {
    outDir, rollupOptions: { input: 'tests/fixtures/speaker-model.html' },
  } });
  server = await preview({ logLevel: 'error', build: { outDir }, preview: { port: 0, host: '127.0.0.1' } });
  const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
  browser = await chromium.launch({ executablePath: process.env.CHROMIUM_EXECUTABLE,
    headless: true, args: ['--autoplay-policy=no-user-gesture-required'] });
  const page = await browser.newPage();
  await page.route(url => url.origin !== origin, route => route.abort());
  const assets = [];
  page.on('request', request => {
    if (new URL(request.url()).pathname.startsWith('/voice-assets/')) assets.push(request.url());
  });
  await page.goto(origin + '/tests/fixtures/speaker-model.html');
  await page.waitForFunction(() => Boolean(window.speakerFixture));
  assert.deepEqual(assets, [], 'importing the browser API must not fetch speaker assets');
  const result = await page.evaluate(() => window.speakerFixture.run());
  console.log(JSON.stringify(result));
  assert.equal(assets.filter(url => url.endsWith('.onnx')).length, 1);
  assert.ok(result.enrolledScore > result.threshold, 'the enrolled voice should pass');
  assert.ok(result.otherScore < result.threshold, 'the other voice should fail');
  assert.ok(result.inputFormatScore > 0.999, 'Float32 and PCM16 should give equivalent embeddings');
  assert.ok(result.seconds >= 25 && Math.abs(result.norm - 1) < 1e-6);
  assert.ok(result.silentRejected, 'silence should not produce a usable embedding');
  for (const codec of ['pcm16', 'ogg-opus']) {
    const run = (voice, enabled) => page.evaluate(({ codec, voice, enabled }) => window.speakerFixture.call(codec, voice, enabled),
      { codec, voice, enabled });
    const baseline = await run('same', false);
    const enrolled = await run('same', true);
    const rejected = await run('different', true);
    console.log(JSON.stringify({ baseline, enrolled, rejected, addedAfterVadMs: enrolled.afterVadMs - baseline.afterVadMs }));
    assert.ok(baseline.types.includes('speech.end') && baseline.audioFrames > 0);
    assert.equal(baseline.decisions.length, 0);
    assert.equal(enrolled.decisions.length, 1);
    assert.ok(enrolled.decisions[0].accepted && enrolled.decisions[0].score >= result.threshold);
    assert.ok(enrolled.types.includes('speech.start') && enrolled.types.includes('speech.end') && enrolled.audioFrames > 0);
    assert.deepEqual(enrolled.prompts, ['Five red birds.']);
    assert.equal(rejected.decisions.length, 1);
    assert.ok(!rejected.decisions[0].accepted && rejected.decisions[0].score < result.threshold);
    assert.ok(!rejected.types.some(type => ['speech.start', 'speech.end', 'speech.discard', 'audio', 'barge_in'].includes(type)));
    assert.deepEqual(rejected.prompts, []);
  }
} finally {
  await browser?.close();
  if (server) await new Promise((resolve, reject) => server.httpServer.close(err => err ? reject(err) : resolve()));
  await rm(outDir, { recursive: true, force: true });
}
