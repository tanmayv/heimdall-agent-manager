// RCA repro (cdl_chat_scroll_rca): after a send, the pinned row must stay at the pin
// position (the --chat-pin-offset slot under the top of the list) whatever happens to
// the rows above it. Asserts the DESIRED behaviour, so it fails while the bug exists.
//
//   PLAYWRIGHT_MODULE=/path/to/node_modules/playwright \
//   PLAYWRIGHT_CHROMIUM=/path/to/chrome \
//   CHAT_SCROLL_EVIDENCE=$HOME/.cache/heimdall-tests/chat-scroll-rca \
//   node tests/e2e/chat_scroll_jump_browser_check.mjs
//
// Starts an isolated Vite server on tests/fixtures/chat-scroll-jump.html (no network).
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { createServer } from 'vite';
import viteConfig from '../../vite.config.js';

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const root = fileURLToPath(new URL('../../', import.meta.url));
const evidence = process.env.CHAT_SCROLL_EVIDENCE || await fs.mkdtemp(path.join(os.tmpdir(), 'chat-scroll-'));
await fs.mkdir(evidence, { recursive: true });
const server = await createServer({ ...viteConfig, configFile: false, root, cacheDir: path.join(evidence, '.vite'),
  server: { host: '127.0.0.1', port: 0, hmr: false } });
await server.listen();
const port = server.httpServer.address().port;
const browser = await chromium.launch({ headless: true, args: ['--no-sandbox'], executablePath: process.env.PLAYWRIGHT_CHROMIUM || undefined });

const TOLERANCE = 2;
const SETTLE_MS = 1200;
// Where the pinned row sits relative to the scroller top, and the slot it should be in.
const measure = (page) => page.evaluate(() => {
  const scroller = document.querySelector('[data-debug-id="thread-scroll"]');
  const row = scroller.querySelector('[data-chat-pin-row="true"]');
  const slot = parseFloat(scroller.style.getPropertyValue('--chat-pin-offset')) || 0;
  if (!row) return { pinned: false, slot, scrollTop: scroller.scrollTop };
  return { pinned: true, slot, top: Math.round(row.getBoundingClientRect().top - scroller.getBoundingClientRect().top),
    scrollTop: Math.round(scroller.scrollTop), scrollHeight: scroller.scrollHeight, clientHeight: scroller.clientHeight };
});
// Per-frame trace of the pinned row's offset and of the two questionnaire rows' heights.
const startTrace = (page) => page.evaluate(() => {
  const scroller = document.querySelector('[data-debug-id="thread-scroll"]');
  const trace = [];
  window.__trace = trace;
  const t0 = performance.now();
  const tick = () => {
    const row = scroller.querySelector('[data-chat-pin-row="true"]');
    const q = (id) => Math.round(document.querySelector(`[data-debug-id="thread-message-${id}"]`)?.getBoundingClientRect().height ?? -1);
    trace.push({ t: Math.round(performance.now() - t0), rowTop: row ? Math.round(row.getBoundingClientRect().top - scroller.getBoundingClientRect().top) : null,
      scrollTop: Math.round(scroller.scrollTop), q20: q('m20'), q26: q('m26') });
    if (performance.now() - t0 < 1500) requestAnimationFrame(tick);
  };
  requestAnimationFrame(tick);
});
const readTrace = (page) => page.evaluate(() => {
  // Keep only frames where something changed.
  const out = [];
  for (const f of window.__trace) {
    const last = out[out.length - 1];
    if (!last || last.rowTop !== f.rowTop || last.scrollTop !== f.scrollTop || last.q20 !== f.q20 || last.q26 !== f.q26) out.push(f);
  }
  return out;
});

// Each scenario: `during` actions at ms after the send (inside the 550ms travel), or
// `after` actions once the travel has settled. Desired: the pinned row ends in its slot.
const call = (expr) => (page) => page.evaluate(expr);
const scenarios = {
  // Plain send in a long chat: the newest row lands in the slot.
  baseline: {},
  // REQ-SCROLL-1: late resizes above the pinned row after the travel.
  refetch_new_metadata: { after: call('window.__chat.refetch()') },
  refetch_stable_metadata: { after: call('window.__chat.refetchStableMetadata()') },
  grow_above_300: { after: call("window.__chat.growAbove('m28', 300)") },
  // The same triggers inside the travel.
  refetch_during_travel: { during: [[120, call('window.__chat.refetch()')]] },
  grow_above_during_travel: { during: [[150, call("window.__chat.growAbove('m28', 300)")]] },
  // REQ-SCROLL-1b: concurrent triggers during the send animation.
  reply_during_travel: { during: [[200, call('window.__chat.reply()')]] },
  tool_events_during_travel: { during: [[80, call('window.__chat.toolEvent()')], [220, call('window.__chat.toolEvent()')], [380, call('window.__chat.toolEvent()')]] },
  delivery_status_during_travel: { during: [[150, call('window.__chat.deliveryStatus(180)')], [450, call('window.__chat.dock(88)')]] },
  burst_during_travel: { during: [[60, call('window.__chat.toolEvent()')], [140, call('window.__chat.deliveryStatus(180)')],
    [200, call('window.__chat.refetch()')], [260, call('window.__chat.reply()')], [330, call('window.__chat.toolEvent()')], [420, call('window.__chat.dock(88)')]] },
  // The same burst after the travel (the reader is parked at the pin).
  burst_after_travel: { after: async (page) => { for (const fn of ['toolEvent()', 'deliveryStatus(180)', 'refetch()', 'reply()', 'toolEvent()', 'dock(88)']) {
    await page.evaluate(`window.__chat.${fn}`); await page.waitForTimeout(70); } } },
};

const results = [];
const failures = [];
try {
  for (const [width, height] of [[1280, 900], [390, 844]]) {
    for (const [name, scenario] of Object.entries(scenarios)) {
      const page = await browser.newPage({ viewport: { width, height } });
      const errors = [];
      page.on('pageerror', (e) => errors.push(e.message));
      page.on('console', (m) => { if (m.type() === 'error') errors.push(`console: ${m.text()}`); });
      await page.route('**/*', (route) => route.request().url().startsWith(`http://127.0.0.1:${port}/`) ? route.continue() : route.abort());
      await page.goto(`http://127.0.0.1:${port}/tests/fixtures/chat-scroll-jump.html`);
      try {
        await page.locator('[data-debug-id="thread-questions-m26-form"] fieldset').first().waitFor({ timeout: 15000 });
      } catch (err) {
        throw new Error(`fixture did not render: ${errors.join(' | ')} :: ${(await page.locator('body').innerText()).slice(0, 400)}`);
      }
      await page.waitForTimeout(300);
      let trace = [];
      if (scenario.during) {
        await startTrace(page);
        await page.evaluate(() => window.__chat.send());
        let elapsed = 0;
        for (const [at, fn] of scenario.during) { await page.waitForTimeout(Math.max(0, at - elapsed)); elapsed = at; await fn(page); }
        await page.waitForTimeout(SETTLE_MS);
        trace = await readTrace(page);
      } else {
        await page.evaluate(() => window.__chat.send());
        await page.waitForTimeout(SETTLE_MS);
      }
      const sent = await measure(page);
      await page.screenshot({ path: path.join(evidence, `${width}-${name}-1-after-send.png`) });
      if (scenario.after) {
        await startTrace(page);
        await scenario.after(page);
        await page.waitForTimeout(700);
        trace = await readTrace(page);
      }
      const final = await measure(page);
      await page.screenshot({ path: path.join(evidence, `${width}-${name}-2-final.png`) });
      const drift = final.pinned ? final.top - final.slot : null;
      const ok = final.pinned && Math.abs(drift) <= TOLERANCE && errors.length === 0;
      const result = { width, name, ok, slot: final.slot, afterSendTop: sent.top, finalTop: final.top, drift, final, trace, errors };
      results.push(result);
      if (!ok) failures.push(`${width}/${name}: pinned row ${final.top}px from the top, slot ${final.slot}px (drift ${drift}px)${errors.length ? ` errors: ${errors.join('; ')}` : ''}`);
      await page.close();
    }
  }
} finally {
  await browser.close();
  await server.close();
}
await fs.writeFile(path.join(evidence, 'results.json'), JSON.stringify(results, null, 2));
for (const r of results) console.log(`${r.ok ? 'PASS' : 'FAIL'} ${r.width}/${r.name}: slot=${r.slot} afterSend=${r.afterSendTop} final=${r.finalTop} drift=${r.drift}`);
console.log(`evidence: ${evidence}`);
if (failures.length) { console.error(`${failures.length} scenario(s) failed:\n${failures.join('\n')}`); process.exit(1); }
console.log('ALL PASS');
