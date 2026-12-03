// Optional local-browser smoke. Set PLAYWRIGHT_MODULE and CHROMIUM to installed tools.
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
import { createServer } from 'vite';

const { PLAYWRIGHT_MODULE, CHROMIUM } = process.env;
assert.ok(PLAYWRIGHT_MODULE && CHROMIUM, 'Set PLAYWRIGHT_MODULE and CHROMIUM');
const { chromium } = await import(pathToFileURL(PLAYWRIGHT_MODULE).href);
const base = '/fixture/preview/';
const server = await createServer({
  base,
  server: { host: '127.0.0.1', port: 0, hmr: false, open: false },
  plugins: [{
    name: 'ui-sounds-fixture',
    configureServer(vite) {
      vite.middlewares.use(async (req, res, next) => {
        if (req.url !== base) return next();
        res.setHeader('Content-Type', 'text/html');
        res.end(await vite.transformIndexHtml(base,
          '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><div id="root"></div><script type="module" src="/tests/helpers/uiSoundsBrowser.tsx"></script></html>'));
      });
    },
  }],
});

let browser;
try {
  await server.listen();
  const { port } = server.httpServer.address();
  const origin = 'http://127.0.0.1:' + port;
  browser = await chromium.launch({ executablePath: CHROMIUM });
  for (const width of [360, 1100]) {
    const page = await browser.newPage({ viewport: { width, height: 800 } });
    await page.route('**/*', route => {
      const url = new URL(route.request().url());
      return url.origin === origin && url.pathname.startsWith(base) ? route.continue() : route.abort();
    });
    await page.addInitScript(() => {
      // Exercise the real audio loader and decoder. Record only successful starts.
      window.soundStarts = [];
      const start = AudioBufferSourceNode.prototype.start;
      AudioBufferSourceNode.prototype.start = function (...args) {
        start.apply(this, args);
        window.soundStarts.push([this.buffer.numberOfChannels, this.buffer.duration]);
      };
      Object.defineProperty(window, 'PushManager', { value: undefined });
    });
    await page.goto(origin + base);
    const toggle = page.getByRole('switch', { name: 'Enable app sounds' });
    const picker = page.getByRole('combobox', { name: 'Message sent sound' });
    const preview = page.getByRole('button', { name: 'Preview sound for message sent' });
    await picker.waitFor();
    assert.equal(await picker.innerText(), 'Click');
    await page.evaluate(() => window.soundFixtureCue('sent:before-gesture'));
    const rows = ['Message sent', 'Message received', 'Question or options card', 'Other action card'];
    for (const [index, name] of rows.entries()) {
      await page.getByRole('button', { name: 'Preview sound for ' + name.toLowerCase() }).click();
      await page.waitForFunction(count => window.soundStarts.length === count, index + 1);
    }
    assert.ok((await page.evaluate(() => window.soundStarts)).every(([channels, duration]) => channels === 2 && duration > 0));
    assert.ok(await picker.evaluate(el => el.getBoundingClientRect().right <= document.documentElement.clientWidth));
    await page.evaluate(() => window.soundFixtureCue('sent:after-gesture'));
    await page.waitForFunction(() => window.soundStarts.length === 5);
    await picker.click();
    await page.getByRole('option', { name: 'None', exact: true }).click();
    assert.ok(await preview.isDisabled());
    await toggle.click();
    await page.reload();
    assert.equal(await picker.innerText(), 'None');
    assert.equal(await toggle.getAttribute('aria-checked'), 'false');
    await page.close();
  }
  console.log('Four WAV previews decoded and played under a nested prefix at phone and desktop widths. None and the master toggle survived reload.');
} finally {
  await browser?.close();
  await server.close();
}
