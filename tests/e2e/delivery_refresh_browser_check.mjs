// PLAYWRIGHT_MODULE=/path/to/playwright-core node tests/e2e/delivery_refresh_browser_check.mjs
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { createServer } from 'vite';

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const server = await createServer({ root: fileURLToPath(new URL('../../', import.meta.url)), server: { host: '127.0.0.1', port: 0 } });
await server.listen();
const origin = `http://127.0.0.1:${server.httpServer.address().port}`;
let browser;
try {
  browser = await chromium.launch({ executablePath: process.env.PLAYWRIGHT_CHROMIUM || undefined, headless: true });
  for (const width of [1280, 390]) {
    const page = await browser.newPage({ viewport: { width, height: 860 } });
    const errors = [];
    page.on('pageerror', (error) => errors.push(error.message));
    await page.route('**/*', (route) => route.request().url().startsWith(origin + '/') ? route.continue() : route.abort());
    await page.clock.install();
    await page.goto(`${origin}/tests/fixtures/delivery-refresh.html`);
    const ticket = page.locator('[aria-label="Ticket delivery"]');
    await ticket.locator(':scope > summary').click();
    await ticket.locator('tbody [aria-label="Unverified"]').waitFor();
    const reads = () => page.evaluate(() => window.deliveryFixture.requests.filter((path) => path.endsWith('/delivery')).length);
    const initial = await reads();
    await page.evaluate(() => window.deliveryFixture.approved());
    await page.waitForFunction((count) => window.deliveryFixture.requests.filter((path) => path.endsWith('/delivery')).length >= count + 2, initial);
    assert.equal(await ticket.locator('summary [aria-label="Unknown"]').count(), 1, 'approval alone is not evidence of landing');
    await page.evaluate(() => window.deliveryFixture.fail(true));
    await page.clock.runFor(3500);
    assert.equal(await ticket.locator('[aria-label="Landed"]').count(), 0, 'a failed observation never claims delivery');
    await page.evaluate(() => { window.deliveryFixture.fail(false); window.deliveryFixture.observe(true); });
    await page.clock.runFor(3500);
    await ticket.locator('summary [aria-label="Landed"]').waitFor();
    await ticket.locator('tbody [aria-label="Landed"]').waitFor();
    await page.locator('section[aria-label="Delivery"] summary [aria-label="Landed"]').waitFor();
    assert.match(await ticket.innerText(), /Submitted 02ab499c · Destination 02ab499c/);
    const settled = await reads();
    await page.clock.runFor(7000);
    assert.equal(await reads(), settled, 'resolved views stop convergence requests');
    await page.evaluate(() => window.deliveryFixture.render(false));
    await page.clock.runFor(7000);
    assert.equal(await reads(), settled, 'hidden panes stay idle');
    await page.evaluate(() => window.deliveryFixture.render(true));
    await page.waitForFunction((count) => window.deliveryFixture.requests.filter((path) => path.endsWith('/delivery')).length > count, settled);
    await page.evaluate(() => window.deliveryFixture.render(true, false));
    await page.waitForFunction(() => !document.querySelector('[aria-label="Ticket delivery"]'));
    const unmounted = await reads();
    await page.clock.runFor(7000);
    assert.equal(await reads(), unmounted);
    assert.deepEqual(errors, []);
    console.log(`PASS ${width}px: approval-before-observation, failure recovery, retired proof, heading/rows, stopped polls and hide/show/unmount; no reload or page errors`);
    await page.close();
  }
} finally {
  if (browser) await browser.close();
  await server.close();
}
