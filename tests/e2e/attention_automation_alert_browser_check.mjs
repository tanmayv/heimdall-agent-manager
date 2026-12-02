// F3 automation delivery alert in the real attention deck, against
// tests/fixtures/attention-automation-alert.tsx (no network). Run with
// PLAYWRIGHT_MODULE pointing to a separately installed playwright module
// (PLAYWRIGHT_CHROMIUM: an already-downloaded browser when the pinned one is missing).
// Screenshots: $AUTOMATION_ALERT_EVIDENCE/alert-<width>-<case>.png.
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { createServer } from 'vite';

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
// Vite needs the real path (a /home symlink makes fixture modules 404).
const root = await fs.realpath(fileURLToPath(new URL('../../', import.meta.url)));
const evidence = process.env.AUTOMATION_ALERT_EVIDENCE || '/tmp/automation-alert-evidence';
await fs.mkdir(evidence, { recursive: true });
const server = await createServer({ root, server: { host: '127.0.0.1', port: 0, strictPort: false } });
await server.listen();
const port = server.httpServer.address().port;
const browser = await chromium.launch({ headless: true, args: ['--no-sandbox'], executablePath: process.env.PLAYWRIGHT_CHROMIUM || undefined });
const failures = [];
const cases = [
  ...[1280, 390].map((width) => ({ width, name: 'startable', query: '' })),
  { width: 1280, name: 'no-start', query: 'start=0' },
  { width: 1280, name: 'startable-light', query: 'theme=light' },
];

try {
  for (const c of cases) {
    const label = `${c.width}/${c.name}`;
    const page = await browser.newPage({ viewport: { width: c.width, height: c.width < 500 ? 844 : 820 } });
    page.on('pageerror', (e) => failures.push(`${label}: ${e.message}`));
    await page.route('**/*', (route) => route.request().url().startsWith(`http://127.0.0.1:${port}/`) ? route.continue() : route.abort());
    await page.goto(`http://127.0.0.1:${port}/tests/fixtures/attention-automation-alert.html?${c.query}`);
    const card = page.locator('[data-attention-card]');
    await card.waitFor();
    await page.waitForTimeout(400);
    const text = await page.locator('body').innerText();
    try {
      assert.match(text, /Automation "Nightly triage" failed for Night bot #1/, 'headline');
      assert.match(text, /did not pick up the prompt/, 'reason');
      assert.match(await page.locator('[role="tab"][aria-selected="true"]').innerText(), /Automations\s*1/, 'opens on the Automations tab');
      assert.doesNotMatch(text, /inst_night|act_nightly|crd_automation/, 'no ids');
      const strip = await page.locator('[role="tablist"]').boundingBox();
      const shown = await page.locator('[role="tab"][aria-selected="true"]').boundingBox();
      assert.ok(shown.x >= strip.x - 1 && shown.x + shown.width <= strip.x + strip.width + 1, `the selected tab is in view (${JSON.stringify({ strip, shown })})`);
      const start = page.getByRole('button', { name: 'Start agent', exact: true });
      assert.equal(await start.count(), c.query.includes('start=0') ? 0 : 1, 'Start agent only when startable');
      await page.screenshot({ path: path.join(evidence, `alert-${c.width}-${c.name}.png`) });
      if (await start.count()) {
        await start.click();
        await page.waitForTimeout(300);
        assert.deepEqual(await page.evaluate(() => window.__accepts), ['/api/v1/cards/crd_automation_act_nightly_inst_night/accept']);
      }
      console.log(`PASS ${label}`);
    } catch (e) {
      failures.push(`${label}: ${e.message}`);
      await page.screenshot({ path: path.join(evidence, `alert-${c.width}-${c.name}-FAIL.png`) });
    }
    await page.close();
  }
} finally {
  await browser.close();
  await server.close();
}
if (failures.length) {
  console.error(failures.join('\n'));
  process.exit(1);
}
console.log(`ALL PASS ${cases.length}/${cases.length}; screenshots in ${evidence}`);
