// EMB-5 evidence: the bridge settings page Semantic search section in each
// state, and the Fleet widget without embedding controls. Real React UI; every
// API is the in-memory fixture in tests/fixtures/bridges-layout.tsx.
// PLAYWRIGHT_MODULE=/path/to/playwright node tests/e2e/bridge_semantic_search_capture.mjs [outdir]
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { createServer } from 'vite';
const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const root = fileURLToPath(new URL('../../', import.meta.url));
const out = process.argv[2] || '/tmp/bridge-semantic-search-evidence';
await fs.mkdir(out, { recursive: true });
const server = await createServer({ root, logLevel: 'error', server: { host: '127.0.0.1', port: 0 } });
await server.listen();
const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
const browser = await chromium.launch({ headless: true, args: ['--no-sandbox'] });
const viewports = [{ width: 1280, height: 860 }, { width: 390, height: 844 }];
const expected = {
  off: /Off\. Search uses keywords only\./,
  downloading: /Downloading model 12 MB \/ 25 MB/,
  building: /Building vectors 1,240 \/ 8,000/,
  ready: /^Ready\. /,
  unsupported: /not available on Windows bridges/,
  error: /SHA-256 pin/,
};
const errors = [];
try {
  for (const viewport of viewports) {
    for (const [state, text] of Object.entries(expected)) {
      const page = await browser.newPage({ viewport });
      page.on('pageerror', (e) => errors.push(`${viewport.width} ${state}: ${e.message}`));
      await page.route('**/*', (route) => route.request().url().startsWith(origin + '/') ? route.continue() : route.abort());
      await page.goto(`${origin}/tests/fixtures/bridges-layout.html?scenario=browser&semantic=${state}#/settings/bridges?bridge=brg_local`);
      const section = page.locator('[data-debug-id="settings-bridge-semantic-brg_local"]');
      const status = page.locator('[data-debug-id="settings-bridge-semantic-brg_local-status"]');
      await status.filter({ hasText: text }).waitFor({ timeout: 15000 });
      const toggle = page.locator('[data-debug-id="settings-bridge-semantic-brg_local-toggle"]');
      assert.equal(await toggle.isDisabled(), state === 'unsupported', `${state} disabled`);
      assert.equal(await toggle.getAttribute('aria-checked'), String(!['off', 'unsupported'].includes(state)), `${state} checked`);
      if (state === 'ready') await page.locator('[data-debug-id="settings-bridge-semantic-brg_local-details-toggle"]').click();
      await section.scrollIntoViewIfNeeded();
      await page.evaluate(() => document.fonts.ready);
      const width = await page.evaluate(() => document.documentElement.scrollWidth);
      assert.ok(width <= viewport.width, `${state} at ${viewport.width}: no horizontal scroll (${width})`);
      await page.screenshot({ path: path.join(out, `bridge-semantic-${state}-${viewport.width}x${viewport.height}.png`) });
      await page.close();
    }
    const page = await browser.newPage({ viewport });
    page.on('pageerror', (e) => errors.push(`${viewport.width} fleet: ${e.message}`));
    await page.route('**/*', (route) => route.request().url().startsWith(origin + '/') ? route.continue() : route.abort());
    await page.goto(`${origin}/tests/fixtures/home-widgets/index.html?fleet-state=normal#/home?widget=fleet&bridge=mock-bridge-0`);
    const link = page.locator('[data-debug-id="home-fleet-semantic-link-mock-bridge-0"]');
    await link.waitFor({ timeout: 15000 });
    assert.equal(await link.getAttribute('href'), '#/settings/bridges?bridge=mock-bridge-0');
    assert.equal(await page.locator('[data-debug-id^="home-fleet-embedding-"]').count(), 0, 'no embedding controls in Fleet');
    assert.equal(await page.getByText('Local search embeddings').count(), 0);
    await link.scrollIntoViewIfNeeded();
    await page.evaluate(() => document.fonts.ready);
    await page.screenshot({ path: path.join(out, `fleet-${viewport.width}x${viewport.height}.png`) });
    await page.close();
  }
  assert.deepEqual(errors, []);
  console.log('captured', (await fs.readdir(out)).length, 'screenshots in', out);
} finally {
  await browser.close();
  await server.close();
}
