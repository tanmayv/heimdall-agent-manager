// Run with PLAYWRIGHT_MODULE, PLAYWRIGHT_CHROMIUM and TOPIC_BATCH_EVIDENCE.
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { createServer } from 'vite';

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const root = await fs.realpath(fileURLToPath(new URL('../../', import.meta.url)));
const evidence = process.env.TOPIC_BATCH_EVIDENCE || await fs.mkdtemp(path.join(os.tmpdir(), 'topic-batch-'));
await fs.mkdir(evidence, { recursive: true });
const server = await createServer({ root, server: { host: '127.0.0.1', port: 0 } });
await server.listen();
const origin = `http://127.0.0.1:${server.httpServer.address().port}`;
let browser;
try {
  browser = await chromium.launch({ headless: true, args: ['--no-sandbox'], executablePath: process.env.PLAYWRIGHT_CHROMIUM || undefined });
  for (const width of [1280, 390]) {
    const page = await browser.newPage({ reducedMotion: 'reduce', viewport: { width, height: 844 } });
    const errors = [];
    page.on('pageerror', (error) => { errors.push(error.message); console.error(error.message); });
    await page.route('**/*', (route) => route.request().url().startsWith(origin + '/') ? route.continue() : route.abort());
    await page.goto(`${origin}/tests/fixtures/knowledge-topic-batch.html`);
    const preview = page.locator('[data-debug-id="knowledge-topic-batch-preview"]:visible').first();
    await preview.getByText('When do we pause releases?').waitFor();
    assert.equal(await preview.getByRole('listitem').count(), 3);
    const text = await preview.innerText();
    for (const expected of ['How do we release?', 'How do we verify the canary before rollout?', 'Who owns production alerts?',
      '2 sections', '1 section unchanged', '0 sections', 'Refresh the release notes and add the freeze policy.']) assert.ok(text.includes(expected), expected);
    assert.ok(await preview.evaluate((node) => node.scrollWidth <= node.clientWidth + 1), 'no horizontal overflow');
    await page.screenshot({ path: path.join(evidence, `topic-batch-${width}.png`) });
    await preview.getByText('Proposed answer', { exact: true }).click();
    await preview.getByText('Check the canary health report.').waitFor();
    await page.getByRole('button', { name: 'Approve', exact: true }).click();
    const metadata = preview.locator('[data-debug-id="knowledge-topic-batch-entry-ktop_owners"]');
    await metadata.getByRole('alert').getByText(/expected revision 2, current 3/).waitFor();
    assert.equal(await preview.getByRole('alert').count(), 1);
    assert.deepEqual(errors, []);
    await page.close();
    console.log(`PASS ${width}px titles, section counts, answer and stale entry placement`);
  }

  const locked = await browser.newPage({ reducedMotion: 'reduce', viewport: { width: 390, height: 844 } });
  await locked.route('**/*', (route) => route.request().url().startsWith(origin + '/') ? route.continue() : route.abort());
  await locked.goto(`${origin}/tests/fixtures/knowledge-topic-batch.html?locked`);
  await locked.getByRole('heading', { name: 'Review changes to 3 knowledge topics' }).waitFor();
  assert.equal(await locked.locator('[data-debug-id="knowledge-topic-batch-preview"]').count(), 0);
  assert.doesNotMatch(await locked.locator('body').innerText(), /canary|release notes|vault:v2/);
  console.log(`PASS locked preview; screenshots in ${evidence}`);
} finally {
  await browser?.close();
  await server.close();
}
