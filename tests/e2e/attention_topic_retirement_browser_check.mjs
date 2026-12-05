// PLAYWRIGHT_MODULE and PLAYWRIGHT_CHROMIUM point to a local Playwright install
// and browser. Pass a directory for the screenshots as the first argument.
import assert from 'node:assert/strict';
import { mkdir, realpath } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createServer } from 'vite';

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const evidence = process.argv[2];
assert.ok(evidence, 'pass a screenshot directory');
await mkdir(evidence, { recursive: true });
const root = await realpath(fileURLToPath(new URL('../../', import.meta.url)));
const server = await createServer({ root, server: { host: '127.0.0.1', port: 0, hmr: false }, cacheDir: join(evidence, 'vite-cache') });
let browser;
try {
  await server.listen();
  const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
  const fixture = origin + '/tests/fixtures/attention-topic-retirement.html';
  browser = await chromium.launch({ executablePath: process.env.PLAYWRIGHT_CHROMIUM });
  for (const [device, viewport] of [
    ['desktop', { width: 1280, height: 820 }],
    ['phone', { width: 390, height: 844 }],
  ]) {
    const page = await browser.newPage({ viewport, hasTouch: device === 'phone', isMobile: device === 'phone' });
    await page.clock.install();
    await page.route('**/*', (route) => new URL(route.request().url()).origin === origin ? route.continue() : route.abort());
    const card = page.locator('[data-attention-card]');
    const error = page.locator('[data-debug-id="attention-deck-error-notice"]');
    const approve = page.getByRole('button', { name: /^Approve(?:\s+A)?$/ });
    const reject = page.getByRole('button', { name: /^Reject(?:\s+X)?$/ });
    const act = (button) => device === 'phone' ? button.tap() : button.click();
    await page.goto(fixture + '?retryable');
    await act(approve);
    await error.getByText(/Could not save the topic/).waitFor();
    await page.screenshot({ path: join(evidence, device + '-decision-error.png') });
    await page.clock.runFor(700); // Pass the double-tap guard before the distinct Reject action.
    await act(reject);
    await page.getByRole('status').filter({ hasText: 'Rejected' }).waitFor();

    await page.goto(fixture);
    await act(approve);
    await error.getByText(/This proposal was removed/).waitFor();
    await card.waitFor({ state: 'hidden' });
    await page.screenshot({ path: join(evidence, device + '-retired.png') });
    await page.reload();
    await page.locator('[data-debug-id="attention-deck-empty"]').waitFor();
    assert.equal(await card.count(), 0);
    console.log('PASS ' + device + ' ' + viewport.width + 'x' + viewport.height);
    await page.close();
  }
} finally {
  await browser?.close();
  await server.close();
}
