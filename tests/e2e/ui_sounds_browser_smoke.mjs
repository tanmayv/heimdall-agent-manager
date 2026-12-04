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
  async function openFixture(page) {
    await page.route('**/*', route => {
      const url = new URL(route.request().url());
      return url.origin === origin && url.pathname.startsWith(base) ? route.continue() : route.abort();
    });
    await page.addInitScript(() => {
      // Exercise the real audio loader and decoder. Record only successful starts.
      window.soundStarts = [];
      window.soundStops = 0;
      const start = AudioBufferSourceNode.prototype.start;
      AudioBufferSourceNode.prototype.start = function (...args) {
        start.apply(this, args);
        window.soundStarts.push([this.buffer.numberOfChannels, this.buffer.duration]);
      };
      const stop = AudioBufferSourceNode.prototype.stop;
      AudioBufferSourceNode.prototype.stop = function (...args) {
        stop.apply(this, args);
        window.soundStops += 1;
      };
    });
    await page.goto(origin + base);
    return page;
  }
  for (const width of [360, 1100]) {
    const page = await openFixture(await browser.newPage({ viewport: { width, height: 800 } }));
    const toggle = page.getByRole('switch', { name: 'Enable app sounds' });
    const picker = page.getByRole('combobox', { name: 'Message sent sound' });
    const preview = page.getByRole('button', { name: 'Preview sound for message sent' });
    await picker.waitFor();
    await page.evaluate(() => window.soundFixtureCue('sent:before-gesture'));
    const rows = [
      ['Message sent', 'Pop'],
      ['Message received', 'Chime'],
      ['Question or options card', 'Alert'],
      ['Other action card', 'Click'],
    ];
    for (const [index, [name, label]] of rows.entries()) {
      assert.equal(await page.getByRole('combobox', { name: name + ' sound' }).innerText(), label);
      await page.getByRole('button', { name: 'Preview sound for ' + name.toLowerCase() }).click();
      await page.waitForFunction(count => window.soundStarts.length === count, index + 1);
    }
    assert.ok((await page.evaluate(() => window.soundStarts)).every(([channels, duration]) => channels === 2 && duration > 0));
    assert.ok(await picker.evaluate(el => el.getBoundingClientRect().right <= document.documentElement.clientWidth));
    await page.evaluate(() => window.soundFixtureCue('sent:after-gesture'));
    await page.waitForFunction(() => window.soundStarts.length === 5);
    const commandToggle = page.getByRole('switch', { name: 'Voice command sound' });
    const commandPreview = page.getByRole('button', { name: 'Preview sound for voice command' });
    assert.equal(await commandToggle.getAttribute('aria-checked'), 'true');
    assert.ok(await commandPreview.evaluate(el => el.getBoundingClientRect().right <= document.documentElement.clientWidth));
    await commandPreview.click();
    await page.waitForFunction(() => window.soundStarts.length === 6);
    const [channels, duration] = await page.evaluate(() => window.soundStarts.at(-1));
    assert.equal(channels, 1);
    assert.ok(duration > 0 && duration <= 0.4);
    await commandToggle.click();
    assert.ok(await commandPreview.isDisabled());
    await toggle.click();
    await commandToggle.click();
    assert.ok(await commandPreview.isDisabled(), 'master also gates the command preview');
    await commandToggle.click();
    await toggle.click();
    await picker.click();
    await page.getByRole('option', { name: 'None', exact: true }).click();
    assert.ok(await preview.isDisabled());
    await toggle.click();
    await page.reload();
    assert.equal(await picker.innerText(), 'None');
    assert.equal(await toggle.getAttribute('aria-checked'), 'false');
    assert.equal(await commandToggle.getAttribute('aria-checked'), 'false');
    await page.close();
  }
  console.log('Four WAV previews and the generated voice command cue played under a nested prefix at phone and desktop widths. None and both sound switches survived reload.');
  const shared = await browser.newContext();
  const tabs = await Promise.all([shared.newPage(), shared.newPage()]);
  await Promise.all(tabs.map(openFixture));
  for (const page of tabs) {
    await page.getByRole('button', { name: 'Preview sound for message sent' }).click();
    await page.waitForFunction(() => window.soundStarts.length === 1);
    await page.evaluate(() => {
      window.soundClock = 1000;
      Date.now = () => window.soundClock;
      Object.defineProperty(performance, 'now', { value: () => window.soundClock });
      window.soundStarts = [];
    });
  }
  async function relay(messageId, time) {
    return Promise.all(tabs.map(page => page.evaluate(async ({ messageId, time }) => {
      window.soundClock = time;
      const [played] = await window.soundFixtureReceive({
        type: 'chat_event', event: 'message_created', created: true,
        direction: 'agent_to_user', message_id: messageId,
      });
      return played;
    }, { messageId, time })));
  }
  async function oneArrival(id, time, previousTotal = 0) {
    const wins = await relay(id, time);
    assert.equal(wins.filter(Boolean).length, 1);
    const winner = tabs[wins.indexOf(true)];
    const previous = await winner.evaluate(() => window.soundStarts.length);
    // Receipt arbitration precedes lazy decode. Synchronize on one actual source start.
    const count = async () => (await Promise.all(tabs.map(page => page.evaluate(() => window.soundStarts.length))))
      .reduce((total, n) => total + n, 0);
    if (await count() < previousTotal + 1) await winner.waitForFunction(before => window.soundStarts.length > before, previous);
    assert.equal(await count(), previousTotal + 1);
    return winner;
  }

  const winner = await oneArrival('msg_shared', 2000);
  const other = tabs.find(page => page !== winner);
  await other.evaluate(() => window.soundFixtureSpeaking(true));
  await winner.waitForFunction(() => window.soundStops > 0);
  assert.deepEqual(await relay('msg_while_other_speaks', 3000), [false, false]);
  await winner.evaluate(() => window.soundFixtureSpeaking(true));
  await other.evaluate(() => window.soundFixtureSpeaking(false));
  assert.deepEqual(await relay('msg_while_winner_speaks', 4000), [false, false]);
  await winner.evaluate(() => window.soundFixtureSpeaking(false));
  assert.deepEqual(await relay('msg_while_winner_speaks', 5000), [false, false], 'a suppressed event never plays as a late duplicate');
  assert.deepEqual(await relay('msg_shared', 6000), [false, false], 'the original receipt remains deduplicated past the burst window');
  await oneArrival('msg_after_speech', 7000, 1);
  await winner.getByRole('switch', { name: 'Enable app sounds' }).click();
  assert.deepEqual(await relay('msg_while_muted', 8000), [false, false], 'the other tab respects the shared master');
  await shared.close();
  console.log('Two same-user tabs played one shared arrival, stopped it on remote speech, and neither played while either tab was speaking.');

  // With either coordination API missing, each renderer can receive its own
  // socket delivery. Focusing the second tab before its delayed copy must
  // still stay silent, including when the first tab is in a live reply.
  for (const missing of ['locks', 'BroadcastChannel']) {
    const legacy = await browser.newContext();
    await legacy.addInitScript((api) => {
      Object.defineProperty(api === 'locks' ? navigator : window, api, { value: undefined });
    }, missing);
    const legacyTabs = await Promise.all([legacy.newPage(), legacy.newPage()]);
    await Promise.all(legacyTabs.map(openFixture));
    const duplicate = {
      type: 'chat_event', event: 'message_created', created: true,
      direction: 'agent_to_user', message_id: 'msg_delayed_duplicate',
    };
    for (const [index, page] of legacyTabs.entries()) {
      await page.bringToFront();
      await page.waitForFunction(() => document.hasFocus());
      await page.getByRole('button', { name: 'Preview sound for message sent' }).click();
      await page.waitForFunction(() => window.soundStarts.length === 1);
      if (index === 0) {
        await page.evaluate(() => window.soundFixtureCue('sent:local'));
        await page.waitForFunction(() => window.soundStarts.length === 2);
      }
      assert.deepEqual(await page.evaluate(payload => window.soundFixtureReceive(payload), duplicate), [false],
        `automatic arrival must be silent with no ${missing}, even while focused`);
      assert.equal(await page.evaluate(() => window.soundStarts.length), index === 0 ? 2 : 1);
      if (index === 0) await page.evaluate(() => window.soundFixtureSpeaking(true));
    }
    await legacy.close();
  }
  console.log('Missing either coordination API kept delayed duplicates silent across a focus switch. Manual previews and local sends still played.');

} finally {
  await browser?.close();
  await server.close();
}
