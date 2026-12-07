// Provider Groups (REQ-PG-6) screenshots of the four mockup states (+ empty) at 1280 and 390.
// PLAYWRIGHT_MODULE=/path/to/playwright node tests/e2e/provider_groups_browser_check.mjs . /tmp/provider-groups-shots
// Captures the Provider Groups fixture at desktop and phone widths.
import fs from 'node:fs/promises';
import path from 'node:path';
import { createRequire } from 'node:module';
import { createServer } from 'vite';
const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_MODULE);
// Vite needs the real path (e.g. /home -> /var/home symlinks break module ids).
const root = await fs.realpath(process.argv[2] || '.');
const out = process.argv[3];
await fs.mkdir(out, { recursive: true });
const server = await createServer({ root, configFile: path.join(root, 'vite.config.js'), server: { host: '127.0.0.1', port: 0 }, logLevel: 'error' });
await server.listen();
const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
const browser = await chromium.launch({ headless: true, args: ['--no-sandbox'] });
const errors = [];
// Warm up: the first load triggers Vite's dependency pre-bundling and a full reload.
{ const warm = await browser.newPage(); warm.on('pageerror', (e) => errors.push('warm-up: ' + e.message)); await warm.goto(origin + '/tests/fixtures/provider-groups.html?view=settings#/settings/provider-groups');
  await warm.locator('[data-debug-id="provider-groups-list"]').first().waitFor({ timeout: 90000 }); await warm.close(); }
try {
  for (const [w, h] of [[1280, 860], [390, 844]]) {
    for (const v of ['settings', 'editor', 'picker', 'running', 'empty']) {
      const page = await browser.newPage({ viewport: { width: w, height: h } });
      page.on('pageerror', (e) => errors.push(v + '@' + w + ': ' + e.message));
      await page.goto(origin + '/tests/fixtures/provider-groups.html?view=' + v + (v === 'editor' ? '#/settings/provider-groups?group=pg_fast' : '#/settings/provider-groups'));
      const sel = { settings: 'provider-groups-list', editor: 'provider-group-editor-entry-1-paused', picker: 'new-convo-manage-groups', running: 'provider-group-run-notice', empty: 'provider-groups-empty' }[v];
      try { await page.locator('[data-debug-id="' + sel + '"]:visible').first().waitFor({ timeout: 30000 }); } catch (e) { errors.push(v + '@' + w + ' wait: ' + e.message.split('\n')[0]); }
      await page.waitForTimeout(400);
      if (w < 768 && (v === 'settings' || v === 'editor' || v === 'empty')) {
        // Phone Settings opens on the category list; open the Provider groups detail.
        const nav = page.locator('[data-debug-id="mobile-nav-item-provider-groups"]');
        if (await nav.count()) { await nav.click(); await page.waitForTimeout(400); }
      }
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth > innerWidth);
      if (overflow) errors.push(v + '@' + w + ': horizontal overflow');
      await page.screenshot({ path: path.join(out, `${v}-${w}.png`) });
      await page.close();
    }
  }
} finally {
  await browser.close();
  await server.close();
}
console.log(JSON.stringify({ errors }, null, 1));
