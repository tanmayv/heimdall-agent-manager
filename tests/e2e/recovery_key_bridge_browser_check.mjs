// REQ-RKB-3/4 visual evidence: screenshots of every recovery-key state on desktop and
// phone, with layout checks (no overlap between the stacked notices, nothing past the
// viewport edge, notices below the window chrome, no horizontal page overflow).
//
// PLAYWRIGHT_MODULE=/path/to/playwright RKB_EVIDENCE=/path/to/output node tests/e2e/recovery_key_bridge_browser_check.mjs
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { createServer } from 'vite';

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const root = fileURLToPath(new URL('../../', import.meta.url));
const evidence = process.env.RKB_EVIDENCE || await fs.mkdtemp(path.join(os.tmpdir(), 'recovery-key-bridge-'));
await fs.mkdir(evidence, { recursive: true });
const server = await createServer({ root, server: { host: '127.0.0.1', port: 0 } });
await server.listen();
const origin = `http://127.0.0.1:${server.httpServer.address().port}`;
const fixture = (view, hash) => `${origin}/tests/fixtures/recovery-key-bridge.html?view=${view}#${hash}`;
const shots = [];
let browser;
try {
  browser = await chromium.launch({ executablePath: process.env.PLAYWRIGHT_CHROMIUM || undefined, headless: true, args: ['--no-sandbox'] });
  for (const [device, width, height] of [['desktop', 1280, 860], ['phone', 360, 780]]) {
    const open = async (view, hash) => {
      const page = await browser.newPage({ viewport: { width, height }, reducedMotion: 'reduce', isMobile: device === 'phone', hasTouch: device === 'phone' });
      const errors = [];
      page.on('pageerror', (error) => errors.push(error.message));
      await page.route('**/*', (route) => route.request().url().startsWith(origin + '/') ? route.continue() : route.abort());
      await page.routeWebSocket('**/*', (route) => route.close());
      await page.goto(fixture(view, hash));
      await page.waitForFunction(() => Boolean(window.rkbFixture));
      return { page, errors, by: (id) => page.locator(`[data-debug-id="${id}"]`) };
    };
    const shot = async (page, errors, name) => {
      await page.evaluate(() => document.fonts.ready.then(() => true));
      assert.deepEqual(errors, [], `${device} ${name}: no page errors`);
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), `${device} ${name}: no horizontal page overflow`);
      const file = path.join(evidence, `${device}-${name}.png`);
      await page.screenshot({ path: file });
      shots.push(file);
    };
    const inViewport = async (locator, label) => {
      const box = await locator.boundingBox();
      assert.ok(box, `${label} is laid out`);
      assert.ok(box.x >= 0 && box.x + box.width <= width + 0.5, `${device} ${label}: inside the viewport horizontally (${JSON.stringify(box)})`);
      return box;
    };

    // (a) the recovery-key notice alone, then (b) stacked with the pending-devices notice.
    {
      const { page, errors, by } = await open('shell', '/home');
      const notice = by('vault-recovery-key-notice');
      await notice.waitFor();
      const r = await inViewport(notice, 'recovery notice');
      const chrome = await page.evaluate(() => {
        const stack = document.querySelector('[data-debug-id="vault-notices"]');
        return stack ? parseFloat(getComputedStyle(stack).top) - 8 : -1;
      });
      assert.ok(chrome >= 0 && r.y >= chrome, `${device}: the notice sits below the window chrome (${r.y} >= ${chrome})`);
      await shot(page, errors, 'a-recovery-notice');
      await page.evaluate(() => window.rkbFixture.addPendingBrowser());
      const pending = by('vault-pending-devices-banner');
      await pending.waitFor();
      const p = await inViewport(pending, 'pending notice');
      const r2 = await inViewport(notice, 'recovery notice (stacked)');
      assert.ok(p.y + p.height <= r2.y, `${device}: the notices do not overlap (pending ends ${p.y + p.height}, recovery starts ${r2.y})`);
      assert.ok(r2.y - (p.y + p.height) >= 7.5, `${device}: the notices keep the gap-2 spacing`);
      await shot(page, errors, 'b-notices-stacked');
      // A recovery key makes the notice go away at once; the pending one stays.
      await page.evaluate(() => window.rkbFixture.addRecoveryKey());
      await notice.waitFor({ state: 'detached' });
      assert.equal(await pending.count(), 1);
      await shot(page, errors, 'b2-after-recovery-key');
      await page.close();
    }

    // (c) /device/add: a bridge is blocked, a browser is not.
    {
      const { page, errors, by } = await open('shell', '/device/add');
      const code = await page.evaluate(() => window.rkbFixture.bridgeCode);
      await by('device-approval-code-input').fill(code);
      await by('device-approval-lookup-btn').click();
      await by('device-approval-review').waitFor();
      assert.equal(await by('device-approval-kind').textContent(), 'Bridge');
      await by('device-approval-recovery-key-required').waitFor();
      assert.equal(await by('device-approval-recovery-key-required-link').getAttribute('href'), '#/settings/devices');
      assert.equal(await by('device-approval-approve-btn').isDisabled(), true, 'bridge Approve is disabled');
      assert.equal(await by('device-approval-deny-btn').isDisabled(), false, 'Deny stays enabled');
      await inViewport(by('device-approval-recovery-key-required'), 'approval warning');
      await by('device-approval-recovery-key-required').scrollIntoViewIfNeeded();
      await shot(page, errors, 'c1-device-add-bridge-blocked');
      await by('device-approval-change-code-btn').click();
      await by('device-approval-code-input').fill(await page.evaluate(() => window.rkbFixture.browserCode));
      await by('device-approval-lookup-btn').click();
      await by('device-approval-review').waitFor();
      assert.equal(await by('device-approval-kind').textContent(), 'Browser');
      assert.equal(await by('device-approval-recovery-key-required').count(), 0, 'no warning for a browser');
      assert.equal(await by('device-approval-approve-btn').isDisabled(), false, 'browser Approve stays enabled');
      await by('device-approval-approve-btn').scrollIntoViewIfNeeded();
      await shot(page, errors, 'c2-device-add-browser-allowed');
      await page.close();
    }

    // (d) LocalBridgeFlow install and identity steps.
    {
      const { page, errors, by } = await open('install', '/');
      await by('setup-install-recovery-key-required').waitFor();
      assert.equal(await by('setup-install-btn').isDisabled(), true);
      await inViewport(by('setup-install-recovery-key-required'), 'install warning');
      await by('setup-install-btn').scrollIntoViewIfNeeded();
      await shot(page, errors, 'd1-install-step');
      await page.close();
    }
    {
      const { page, errors, by } = await open('identity', '/');
      await by('setup-identity-recovery-key-required').waitFor();
      assert.equal(await by('setup-identity-approve-btn').isDisabled(), true);
      await inViewport(by('setup-identity-recovery-key-required'), 'identity warning');
      await by('setup-identity-approve-btn').scrollIntoViewIfNeeded();
      await shot(page, errors, 'd2-identity-step');
      await page.evaluate(() => window.rkbFixture.addRecoveryKey());
      await by('setup-identity-recovery-key-required').waitFor({ state: 'detached' });
      assert.equal(await by('setup-identity-approve-btn').isDisabled(), false, 'Approve enables once a recovery key exists');
      await shot(page, errors, 'd3-identity-step-after-recovery-key');
      await page.close();
    }

    // (e) Settings > This machine with no bridge.
    {
      const { page, errors, by } = await open('settings', '/');
      await by('settings-this-machine-recovery-key-required').waitFor();
      assert.equal(await by('settings-this-machine-setup-btn').isDisabled(), true);
      await inViewport(by('settings-this-machine-recovery-key-required'), 'settings warning');
      await shot(page, errors, 'e-settings-this-machine');
      await page.close();
    }
  }
} finally {
  await browser?.close();
  await server.close();
}
console.log(`recovery-key-bridge browser check passed: ${shots.length} screenshots in ${evidence}`);
for (const file of shots) console.log(file);
