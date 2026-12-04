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
  browser = await chromium.launch({ executablePath: process.env.CHROMIUM_EXECUTABLE, headless: true });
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
} finally {
  await browser?.close();
  if (server) await new Promise((resolve, reject) => server.httpServer.close(err => err ? reject(err) : resolve()));
  await rm(outDir, { recursive: true, force: true });
}
