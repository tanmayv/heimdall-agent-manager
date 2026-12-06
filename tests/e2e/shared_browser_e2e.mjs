// End-to-end check of the shared browser (docs/shared-browser.md) on a private
// Hub + bridge built from this checkout. Nothing touches a real Hub or bridge:
// the stack runs under a temp root with its own HOME (lib/sharedBrowserStack.mjs).
//
// A person (headless Chromium driving the real UI) opens a page in a Browser tab
// of the side panel; an agent (Playwright over the bridge's CDP proxy, as agents
// connect through HEIMDALL_BROWSER_CDP_PORT) clicks with its cursor shown; the
// person takes control, the agent is refused, the person releases and the agent
// resumes; a second Browser tab opens another page; frame rate and bandwidth are
// measured on a scrolling page; the Browser tab is checked at phone width.
//
//   HEIMDALL_E2E_BIN_DIR=<dir with ham-hub ham-bridge ham-ctl ham-dev-proxy ham-pty-host> \
//   HEIMDALL_E2E_PLAYWRIGHT_CORE=<playwright-core package dir> \
//   [HEIMDALL_E2E_CHROMIUM=<chrome>] [HEIMDALL_E2E_NATS_BIN=<nats-server>] \
//   [HEIMDALL_E2E_OUT=<screenshots dir>] node tests/e2e/shared_browser_e2e.mjs
//
// The binaries must run on the host (not only inside a nix-portable namespace).
// HEIMDALL_E2E_CHROMIUM defaults to the newest ~/.cache/ms-playwright Chromium.
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';
import { startSharedBrowserStack, waitFor } from './lib/sharedBrowserStack.mjs';

const binDir = path.resolve(process.env.HEIMDALL_E2E_BIN_DIR || '');
const playwrightDir = process.env.HEIMDALL_E2E_PLAYWRIGHT_CORE;
assert.ok(process.env.HEIMDALL_E2E_BIN_DIR, 'set HEIMDALL_E2E_BIN_DIR');
assert.ok(playwrightDir, 'set HEIMDALL_E2E_PLAYWRIGHT_CORE to a playwright-core package directory');
const chromiumPath = process.env.HEIMDALL_E2E_CHROMIUM || await newestPlaywrightChromium();
const out = path.resolve(process.env.HEIMDALL_E2E_OUT || path.join(os.tmpdir(), 'shared-browser-e2e'));
await fs.mkdir(out, { recursive: true });
const { chromium } = (await import(pathToFileURL(path.join(playwrightDir, 'index.js')).href)).default;

async function newestPlaywrightChromium() {
  const cache = path.join(os.homedir(), '.cache', 'ms-playwright');
  const revs = (await fs.readdir(cache)).filter(d => /^chromium-\d+$/.test(d)).sort((a, b) => Number(b.slice(9)) - Number(a.slice(9)));
  for (const rev of revs) {
    for (const sub of ['chrome-linux64', 'chrome-linux']) {
      const candidate = path.join(cache, rev, sub, 'chrome');
      if (await fs.access(candidate).then(() => true, () => false)) return candidate;
    }
  }
  throw new Error('no Chromium in ' + cache + '; set HEIMDALL_E2E_CHROMIUM');
}

// --- Fixture site: a fixed button and a long page of varied rows. ----------
const ROWS = Array.from({ length: 240 }, (_, i) => {
  const hue = (i * 37) % 360;
  return '<div class="row" style="background:linear-gradient(90deg,hsl(' + hue + ' 70% 85%),hsl(' + ((hue + 90) % 360)
    + ' 60% 60%))"><b>Row ' + i + '</b> The quick brown fox jumps over the lazy dog, ' + 'lorem ipsum '.repeat(1 + (i % 5)) + '</div>';
}).join('');
const page = (title, extra = '') => '<!doctype html><meta charset="utf-8"><title>' + title + '</title><style>'
  + 'body{margin:0;font:22px sans-serif;background:#f5f5f0}#go{position:fixed;left:40px;top:40px;width:320px;height:120px;'
  + 'font-size:28px;z-index:2}.row{height:150px;display:flex;align-items:center;gap:16px;padding-left:420px;'
  + 'border-bottom:1px solid #888}</style><button id="go" data-n="0" onclick="this.dataset.n=+this.dataset.n+1;'
  + 'this.textContent=\'Clicked \'+this.dataset.n;this.style.background=[\'#9cf\',\'#fc9\',\'#9f9\'][this.dataset.n%3]">'
  + 'Click me</button>' + extra;
const fixture = http.createServer((req, res) => {
  const body = req.url === '/two' ? page('Fixture two', '<h1 style="margin:220px 40px">Second page</h1>') : page('Fixture one', ROWS);
  res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
  res.end(body);
});
await new Promise(resolve => fixture.listen(0, '127.0.0.1', resolve));
const site = 'http://127.0.0.1:' + fixture.address().port;

const results = { steps: [], metrics: {}, screenshots: [] };
const step = (name, detail = '') => { results.steps.push({ name, detail }); console.log('PASS ' + name + (detail ? ': ' + detail : '')); };
let shotIndex = 0;
const shot = async (target, name, options = {}) => {
  const file = path.join(out, String(++shotIndex).padStart(2, '0') + '-' + name + '.png');
  await target.screenshot({ path: file, ...options });
  results.screenshots.push(path.basename(file));
  return file;
};
const sel = id => '[data-debug-id="' + id + '"]';

let stack, userBrowser, agentBrowser;
try {
  stack = await startSharedBrowserStack({ binDir, chromium: chromiumPath, natsBin: process.env.HEIMDALL_E2E_NATS_BIN || '' });
  // The side panel lives in a conversation; the bridge's seeded sample chain
  // gives one (its coordinator conversation) without launching an agent.
  const [[chainId] = []] = await stack.sql('SELECT chain_id FROM task_chains ORDER BY created_at LIMIT 1');
  assert.ok(chainId, 'the seeded sample chain exists');
  const conversation = stack.uiOrigin + '/#/conversations/chain:' + encodeURIComponent(chainId);

  // --- The person: real UI in headless Chromium. ---------------------------
  userBrowser = await chromium.launch({ executablePath: chromiumPath, headless: true });
  const context = await userBrowser.newContext({ viewport: { width: 1600, height: 1000 } });
  const ui = await context.newPage();
  const errors = [];
  ui.on('pageerror', error => errors.push(String(error)));
  // Viewer socket accounting: binary frame bytes in, acks out.
  const wire = { bytes: 0, pieces: 0, acks: 0, lastSeq: 0, inputs: 0 };
  ui.on('websocket', ws => {
    if (!ws.url().includes('/browser/sessions/')) return;
    ws.on('framereceived', ({ payload }) => {
      if (typeof payload !== 'string') { wire.bytes += payload.length; wire.pieces += 1; }
    });
    ws.on('framesent', ({ payload }) => {
      if (typeof payload !== 'string') return;
      const message = JSON.parse(payload);
      if (message.type === 'browser_viewer_ack') { wire.acks += 1; wire.lastSeq = message.payload.frame_seq; }
      if (message.type === 'browser_viewer_input') wire.inputs += 1;
    });
  });
  await ui.goto(stack.uiOrigin + '/', { waitUntil: 'domcontentloaded' });
  await stack.approveDevice(await ui.locator(sel('device-waiting-code')).innerText({ timeout: 60000 }));
  await ui.waitForFunction(() => !location.hash.includes('/device'), null, { timeout: 60000 });
  await ui.goto(conversation);
  await ui.locator(sel('workspace-aux-toggle')).click();

  const openBrowserTab = async url => {
    const launcher = ui.locator(sel('aux-launcher-card-browser'));
    if (!await launcher.isVisible()) await ui.locator('[data-debug-id^="aux-new-tab-btn-"]').first().click();
    await launcher.click();
    await ui.locator(sel('browser-picker-bridge-' + stack.bridgeId)).click();
    await ui.locator(sel('browser-picker-url')).fill(url);
    await ui.locator(sel('browser-picker-open')).click();
    await ui.locator(sel('browser-canvas')).waitFor({ timeout: 30000 });
    await waitFor(async () => (await ui.locator(sel('browser-control-state')).innerText()) === 'View only', 'the live view', 30000);
  };

  // 1. The person opens a URL in a Browser tab.
  await openBrowserTab(site + '/');
  await waitFor(async () => (await ui.locator(sel('browser-canvas')).getAttribute('aria-label')) === 'Shared browser: Fixture one', 'tab title', 15000);
  await waitFor(() => wire.acks >= 1, 'a first drawn frame', 15000);
  const [session] = (await stack.api('/browser/sessions')).filter(s => s.url.startsWith(site));
  assert.ok(session, 'the Hub lists the person\'s session');
  await delay(800);
  await shot(ui, 'person-opened-page');
  step('person opens a URL in a Browser tab', 'session ' + session.session_id + ', frames drawn ' + wire.acks);

  // 2. The agent connects through the CDP proxy and clicks; its cursor shows.
  agentBrowser = await chromium.connectOverCDP('http://127.0.0.1:' + stack.agentPort);
  const agentPage = await waitFor(() => agentBrowser.contexts().flatMap(c => c.pages()).find(p => p.url().startsWith(site + '/')),
    'the session tab through the proxy', 15000);
  const clicks = () => agentPage.evaluate(() => Number(document.getElementById('go').dataset.n));
  // The tab's layout viewport: viewer frames and the agent cursor are normalized to it.
  const layout = await agentPage.evaluate(() => ({ width: innerWidth, height: innerHeight }));
  results.metrics.tab_viewport = layout;
  assert.deepEqual(layout, { width: 1280, height: 800 }, 'a session tab gets the default 1280x800 page');
  await agentPage.mouse.move(120, 80);
  await agentPage.mouse.move(200, 100, { steps: 5 });
  await agentPage.mouse.click(200, 100);
  assert.equal(await clicks(), 1, 'the agent click reached the page');
  // The cursor element is a zero-size anchor; its pointer glyph and label are what show.
  await ui.locator(sel('browser-agent-cursor')).waitFor({ state: 'attached', timeout: 5000 });
  await ui.locator(sel('browser-agent-cursor')).getByText('Agent').waitFor({ state: 'visible', timeout: 5000 });
  await ui.locator(sel('browser-agent-click')).waitFor({ state: 'attached', timeout: 5000 });
  await delay(300);
  await shot(ui, 'agent-click-with-cursor');
  const cursorBox = await ui.locator(sel('browser-agent-cursor')).boundingBox();
  const canvasBox = await ui.locator(sel('browser-canvas')).boundingBox();
  const cursorAt = { x: (cursorBox.x - canvasBox.x) / canvasBox.width, y: (cursorBox.y - canvasBox.y) / canvasBox.height };
  const expected = { x: 200 / layout.width, y: 100 / layout.height };
  assert.ok(Math.abs(cursorAt.x - expected.x) < 0.02 && Math.abs(cursorAt.y - expected.y) < 0.02,
    'the cursor sits where the agent clicked: ' + JSON.stringify({ cursorAt, expected }));
  step('agent clicks through the proxy with its cursor visible', 'cursor at ' + cursorAt.x.toFixed(3) + ',' + cursorAt.y.toFixed(3)
    + ' of the frame (expected ' + expected.x.toFixed(3) + ',' + expected.y.toFixed(3) + ' in a ' + layout.width + 'x' + layout.height + ' tab)');

  // 3. The person takes control: agent input is refused, reads still work.
  await ui.locator(sel('browser-control-toggle')).click();
  await waitFor(async () => (await ui.locator(sel('browser-control-state')).innerText()) === 'You have control', 'person control', 10000);
  let refusal = '';
  try { await agentPage.mouse.click(200, 100); } catch (error) { refusal = String(error.message); }
  assert.match(refusal, /human has control, wait/, 'the proxy refuses agent input while a person holds control');
  assert.equal(await clicks(), 1, 'the refused click never reached the page');
  assert.equal(await agentPage.title(), 'Fixture one', 'agent reads still work under person control');
  // The person clicks the button through the viewer.
  const box = await ui.locator(sel('browser-canvas')).boundingBox();
  await ui.mouse.click(box.x + box.width * 200 / layout.width, box.y + box.height * 100 / layout.height);
  await waitFor(async () => (await clicks()) === 2, 'the person\'s click on the page', 10000);
  await delay(500);
  await shot(ui, 'person-in-control');
  step('person takes control; agent is refused, reads still pass', refusal.split('\n')[0].slice(0, 160));

  // 4. The person releases; the agent resumes.
  await ui.locator(sel('browser-control-toggle')).click();
  await waitFor(async () => (await ui.locator(sel('browser-control-state')).innerText()) === 'View only', 'release', 10000);
  await agentPage.mouse.click(200, 100);
  assert.equal(await clicks(), 3, 'the agent click after release reached the page');
  await delay(400);
  await shot(ui, 'agent-resumes-after-release');
  step('agent resumes after the person releases', 'button count 3');

  // 5. Frame rate and bandwidth: idle, then the agent scrolls the long page.
  const measure = async (label, seconds, during) => {
    const start = { ...wire };
    const t0 = Date.now();
    const work = during ? during(t0 + seconds * 1000) : delay(seconds * 1000);
    await work;
    const elapsed = (Date.now() - t0) / 1000;
    const metric = {
      seconds: Number(elapsed.toFixed(2)),
      frames: wire.acks - start.acks,
      fps: Number(((wire.acks - start.acks) / elapsed).toFixed(1)),
      kbytes_per_s: Number(((wire.bytes - start.bytes) / 1024 / elapsed).toFixed(1)),
      avg_frame_kb: wire.acks > start.acks ? Number(((wire.bytes - start.bytes) / 1024 / (wire.acks - start.acks)).toFixed(1)) : 0,
    };
    results.metrics[label] = metric;
    console.log('METRIC ' + label + ' ' + JSON.stringify(metric));
    return metric;
  };
  const viewSize = await ui.locator(sel('browser-canvas')).boundingBox();
  results.metrics.viewer = { canvas_css: Math.round(viewSize.width) + 'x' + Math.round(viewSize.height), dpr: 1 };
  await delay(1500);
  const idle = await measure('idle', 4);
  await agentPage.mouse.move(700, 400);
  const scroll = await measure('agent_wheel_scroll', 8, async until => {
    while (Date.now() < until) { await agentPage.mouse.wheel(0, 90); await delay(33); }
  });
  await delay(1200);
  const settle = await measure('after_scroll_settle', 3);
  await shot(ui, 'after-scroll');
  // Continuous page-driven scrolling (every animation frame) shows the pipeline's
  // own ceiling, without the agent's input rate in the way.
  const rafScroll = until => agentPage.evaluate(ms => new Promise(resolve => {
    const end = performance.now() + ms;
    const tick = () => { scrollBy(0, 6); if (performance.now() < end) requestAnimationFrame(tick); else resolve(); };
    requestAnimationFrame(tick);
  }), until - Date.now());
  await agentPage.evaluate(() => scrollTo(0, 0));
  await delay(1500);
  const raf = await measure('raf_scroll_side_panel', 6, rafScroll);
  // The same with the side panel maximized: a larger viewer gets larger frames.
  await ui.locator('[data-debug-id^="aux-maximize-btn-"]').first().click();
  await delay(1500);
  const bigBox = await ui.locator(sel('browser-canvas')).boundingBox();
  results.metrics.viewer_maximized = { canvas_css: Math.round(bigBox.width) + 'x' + Math.round(bigBox.height), dpr: 1 };
  const rafBig = await measure('raf_scroll_maximized', 6, rafScroll);
  await delay(1200);
  await shot(ui, 'maximized-after-scroll');
  await ui.locator('[data-debug-id^="aux-maximize-btn-"]').first().click();
  assert.ok(scroll.fps >= 10, 'scrolling streams at least 10 fps (got ' + scroll.fps + ')');
  assert.ok(raf.fps >= 15 && rafBig.fps >= 10, 'continuous scrolling streams smoothly: ' + raf.fps + ' / ' + rafBig.fps + ' fps');
  assert.ok(idle.fps <= 2, 'an idle page stays quiet (got ' + idle.fps + ' fps)');
  step('frame rate and bandwidth measured', 'wheel ' + scroll.fps + ' fps / ' + scroll.kbytes_per_s + ' KB/s; rAF '
    + raf.fps + ' fps / ' + raf.kbytes_per_s + ' KB/s; maximized rAF ' + rafBig.fps + ' fps / ' + rafBig.kbytes_per_s
    + ' KB/s; idle ' + idle.fps + ' fps; settle ' + settle.frames + ' frames');

  // 6. A second Browser tab on another page, both open at once.
  await openBrowserTab(site + '/two');
  await waitFor(async () => (await ui.locator(sel('browser-canvas')).getAttribute('aria-label')) === 'Shared browser: Fixture two', 'second tab title', 15000);
  const tabs = ui.locator('[data-debug-id^="aux-tab-browser__"]');
  assert.equal(await tabs.count(), 2, 'two Browser tabs in the strip');
  await delay(600);
  await shot(ui, 'two-browser-tabs-second-active');
  await tabs.first().click();
  await waitFor(async () => (await ui.locator(sel('browser-canvas')).getAttribute('aria-label')) === 'Shared browser: Fixture one', 'first tab again', 15000);
  await waitFor(async () => (await ui.locator(sel('browser-control-state')).innerText()) === 'View only', 'first tab live', 15000);
  await delay(800);
  await shot(ui, 'two-browser-tabs-first-active');
  const live = (await stack.api('/browser/sessions')).filter(s => s.url.startsWith(site));
  assert.equal(live.length, 2, 'both sessions live on the Hub');
  step('two Browser tabs open at once', live.map(s => s.title).join(' + '));

  // 7. Phone width: the Browser tab fits without horizontal scroll.
  await ui.setViewportSize({ width: 390, height: 844 });
  await ui.reload();
  await ui.waitForLoadState('domcontentloaded');
  const toggle = ui.locator(sel('workspace-aux-toggle'));
  await toggle.waitFor({ timeout: 30000 });
  if ((await toggle.getAttribute('aria-pressed')) !== 'true') await toggle.click();
  await ui.locator(sel('browser-canvas')).waitFor({ timeout: 30000 });
  await waitFor(async () => (await ui.locator(sel('browser-control-state')).innerText()) === 'View only', 'phone live view', 30000);
  await delay(1000);
  await shot(ui, 'phone-width-view-only');
  await ui.locator(sel('browser-control-toggle')).click();
  await waitFor(async () => (await ui.locator(sel('browser-control-state')).innerText()) === 'You have control', 'phone control', 10000);
  await delay(500);
  await shot(ui, 'phone-width-in-control');
  const overflow = await ui.evaluate(() => {
    const width = document.documentElement.clientWidth;
    const wide = [...document.querySelectorAll('[data-debug-id^="browser-"]')]
      .filter(el => el.getBoundingClientRect().right > width + 1).map(el => el.getAttribute('data-debug-id'));
    return { scrollWidth: document.documentElement.scrollWidth, width, wide };
  });
  assert.ok(overflow.scrollWidth <= overflow.width, 'no horizontal page scroll at phone width: ' + JSON.stringify(overflow));
  assert.deepEqual(overflow.wide, [], 'no Browser tab element past the right edge');
  await ui.locator(sel('browser-control-toggle')).click();
  step('phone-width layout', 'scrollWidth ' + overflow.scrollWidth + ' <= ' + overflow.width + ', no Browser element past the edge');

  assert.deepEqual(errors, [], 'no uncaught page errors in the UI');
  results.ok = true;
} finally {
  await fs.writeFile(path.join(out, 'results.json'), JSON.stringify(results, null, 2));
  await agentBrowser?.close().catch(() => {});
  await userBrowser?.close().catch(() => {});
  fixture.close();
  if (stack && !process.env.HEIMDALL_E2E_KEEP) await stack.stop();
  console.log('screenshots and results in ' + out);
}
