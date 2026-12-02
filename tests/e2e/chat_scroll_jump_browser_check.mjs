// Regression check (cdl_chat_scroll_rca repro, cdl_chat_scroll_fix): after a send, the
// pinned row must stay at the pin position (the --chat-pin-offset slot under the top of
// the list) whatever happens to the rows above it (REQ-SCROLL-3/4). A question-card submit
// pins its answer row the same way, animated and without a jump (REQ-SCROLL-3b). A reader
// who scrolled away keeps the row they read (REQ-SCROLL-4/5), and reduced motion skips the
// animation (REQ-SCROLL-5). Before the fix 10 of the original 22 scenarios failed.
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

// ---- Custom scenarios (cdl_chat_scroll_fix) ----------------------------------------
const SCROLLER = '[data-debug-id="thread-scroll"]';
// Rows are found by their debug id (the fixture's message id is its key), so the check
// also runs against the code before the fix, which had no row-key attribute.
const ROWS_JS = `(scroller) => [...scroller.querySelector('[data-debug-id="thread-messages-container"]').children]
  .filter((el) => el.dataset.debugId?.startsWith('thread-message-'))
  .map((el) => Object.assign(el, { rowKey: el.dataset.debugId.slice('thread-message-'.length) }))`;
const wheelOver = async (page, dy) => {
  const box = await page.locator(SCROLLER).boundingBox();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.wheel(0, dy);
};
const sendAndSettle = async (page) => { await page.evaluate(() => window.__chat.send()); await page.waitForTimeout(SETTLE_MS); };
// The first row the reader sees, its top (px from the scroller top) and the row above it.
const readRow = (page) => page.evaluate(([sel, rowsJs]) => {
  const scroller = document.querySelector(sel);
  const top = scroller.getBoundingClientRect().top;
  const rows = eval(rowsJs)(scroller);
  const i = rows.findIndex((r) => r.getBoundingClientRect().bottom > top + 0.5);
  return { key: rows[i].rowKey, prevKey: rows[i - 1]?.rowKey, top: Math.round(rows[i].getBoundingClientRect().top - top) };
}, [SCROLLER, ROWS_JS]);
const topOf = (page, key) => page.evaluate(([sel, k, rowsJs]) => {
  const scroller = document.querySelector(sel);
  const row = eval(rowsJs)(scroller).find((r) => r.rowKey === k);
  return row ? Math.round(row.getBoundingClientRect().top - scroller.getBoundingClientRect().top) : null;
}, [SCROLLER, key, ROWS_JS]);

// REQ-SCROLL-3b: the reader scrolls down to a question card, answers and submits it.
// Desired: the card does not jump while the answer is on its way, then the answer row
// travels (animated, monotonically upward) into the pin slot and stays there.
async function answerCard(page, { sendFirst = true, rowFirst = false, reduced = false } = {}) {
  if (sendFirst) await sendAndSettle(page);
  if (rowFirst) await page.evaluate(() => { window.__chat.answerRowFirst = true; });
  await page.evaluate(() => window.__chat.askQuestion());
  const ask = await page.evaluate(() => [...document.querySelectorAll('[data-debug-id^="thread-message-ask_"]')].pop().dataset.debugId.slice('thread-message-'.length));
  const prefix = `thread-questions-${ask}`;
  await page.locator(`[data-debug-id="${prefix}-form"] fieldset`).first().waitFor();
  await wheelOver(page, 4000);
  await page.waitForTimeout(500);
  await page.locator(`[data-debug-id="${prefix}-question-target-choice-staging"]`).click();
  await page.locator(`[data-debug-id="${prefix}-question-checks-choice-smoke"]`).click();
  await page.waitForTimeout(300);
  const answerKey = `answer_${ask}`;
  await page.evaluate(([sel, askKey, answer, rowsJs]) => {
    const scroller = document.querySelector(sel);
    const trace = [];
    window.__qtrace = trace;
    const t0 = performance.now();
    const find = (k) => eval(rowsJs)(scroller).find((r) => r.rowKey === k);
    const tick = () => {
      const s = scroller.getBoundingClientRect().top;
      const card = find(askKey);
      const row = find(answer);
      const body = row?.querySelector('[data-chat-body]');
      trace.push({ t: Math.round(performance.now() - t0), scrollTop: Math.round(scroller.scrollTop),
        cardTop: card ? Math.round(card.getBoundingClientRect().top - s) : null,
        answerTop: body ? Math.round(body.getBoundingClientRect().top - s) : null,
        animating: row ? row.getAnimations({ subtree: true }).length > 0 : false });
      if (performance.now() - t0 < 2200) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  }, [SCROLLER, ask, answerKey, ROWS_JS]);
  await page.locator(`[data-debug-id="${prefix}-submit"]`).click();
  await page.waitForTimeout(2300);
  const trace = await page.evaluate(() => window.__qtrace);
  const final = await measure(page);
  const pinnedKey = await page.evaluate((sel) => document.querySelector(sel).querySelector('[data-chat-pin-row="true"]')?.dataset.debugId?.slice('thread-message-'.length) ?? null, SCROLLER);
  const before = trace.filter((f) => f.answerTop === null);
  const travel = trace.filter((f) => f.answerTop !== null);
  const cardDrift = before.length ? Math.max(...before.map((f) => Math.abs(f.cardTop - before[0].cardTop))) : 0;
  // Frame-to-frame the answer bubble only moves up (or holds): no jump back down.
  let worstDown = 0;
  for (let i = 1; i < travel.length; i += 1) worstDown = Math.max(worstDown, travel[i].answerTop - travel[i - 1].answerTop);
  const animated = travel.some((f) => f.animating);
  const checks = {
    pinnedAnswer: pinnedKey === answerKey,
    inSlot: final.pinned && Math.abs(final.top - final.slot) <= TOLERANCE,
    noJumpBeforeAnswer: cardDrift <= TOLERANCE,
    monotonicTravel: worstDown <= TOLERANCE,
    animation: reduced ? !animated : animated,
  };
  return { ok: Object.values(checks).every(Boolean), checks, slot: final.slot, finalTop: final.top, drift: final.pinned ? final.top - final.slot : null,
    cardDrift, worstDown, pinnedKey, trace: trace.filter((f, i) => i === 0 || JSON.stringify(f) !== JSON.stringify({ ...trace[i - 1], t: f.t })) };
}

// REQ-SCROLL-4/5: after scrolling up, the row being read stays put when content above it
// changes (growth, an older page prepended).
async function readingKeepsRow(page, action) {
  await sendAndSettle(page);
  await wheelOver(page, -700);
  await page.waitForTimeout(600);
  const before = await readRow(page);
  await action(page, before);
  await page.waitForTimeout(700);
  const after = await topOf(page, before.key);
  const drift = after === null ? null : after - before.top;
  return { ok: drift !== null && Math.abs(drift) <= TOLERANCE, checks: { rowKept: drift !== null && Math.abs(drift) <= TOLERANCE },
    readKey: before.key, slot: before.top, finalTop: after, drift };
}

// REQ-SCROLL-5: a wheel-up during the send travel lands it at once and is never undone.
async function wheelUpMidTravel(page) {
  await page.evaluate(() => window.__chat.send());
  await page.waitForTimeout(150);
  await wheelOver(page, -400);
  await page.waitForTimeout(500);
  const a = await measure(page);
  await page.waitForTimeout(1000);
  const b = await measure(page);
  const checks = { readerWon: b.top - b.slot > 50, notPulledBack: Math.abs(b.scrollTop - a.scrollTop) <= 1 };
  return { ok: Object.values(checks).every(Boolean), checks, slot: b.slot, finalTop: b.top, drift: b.top - b.slot };
}

// REQ-SCROLL-5: reduced motion lands the send in the slot at once, without animation.
async function reducedMotionSend(page) {
  await page.evaluate(() => window.__chat.send());
  await page.waitForTimeout(80);
  const m = await measure(page);
  const animating = await page.evaluate((sel) => document.querySelector(sel).getAnimations({ subtree: true }).length > 0, SCROLLER);
  const checks = { inSlot: m.pinned && Math.abs(m.top - m.slot) <= TOLERANCE, noAnimation: !animating };
  return { ok: Object.values(checks).every(Boolean), checks, slot: m.slot, finalTop: m.top, drift: m.top - m.slot };
}

const custom = {
  question_submit_after_send: { run: (page) => answerCard(page) },
  question_submit_fresh_chat: { run: (page) => answerCard(page, { sendFirst: false }) },
  question_submit_row_before_post: { run: (page) => answerCard(page, { rowFirst: true }) },
  question_submit_reduced_motion: { reducedMotion: 'reduce', run: (page) => answerCard(page, { reduced: true }) },
  reading_grow_above: { run: (page) => readingKeepsRow(page, (p, row) => p.evaluate(([k]) => window.__chat.growAbove(k, 300), [row.prevKey])) },
  reading_refetch: { run: (page) => readingKeepsRow(page, (p) => p.evaluate(() => window.__chat.refetch())) },
  reading_prepend_older: { run: (page) => readingKeepsRow(page, (p) => p.evaluate(() => window.__chat.prependOlder(5))) },
  wheel_up_mid_travel: { run: wheelUpMidTravel },
  reduced_motion_send: { reducedMotion: 'reduce', run: reducedMotionSend },
};

const results = [];
const failures = [];
try {
  for (const [width, height] of [[1280, 900], [390, 844]]) {
    // CHAT_SCROLL_ONLY=name1,name2 runs a subset (debugging).
    const only = (process.env.CHAT_SCROLL_ONLY || '').split(',').filter(Boolean);
    for (const [name, scenario] of [...Object.entries(scenarios), ...Object.entries(custom)]) {
      if (only.length && !only.includes(name)) continue;
      const page = await browser.newPage({ viewport: { width, height }, reducedMotion: scenario.reducedMotion ?? 'no-preference' });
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
      if (scenario.run) {
        const r = await scenario.run(page);
        await page.screenshot({ path: path.join(evidence, `${width}-${name}-2-final.png`) });
        const ok = r.ok && errors.length === 0;
        results.push({ width, name, ...r, ok, afterSendTop: r.slot, errors });
        if (!ok) failures.push(`${width}/${name}: ${JSON.stringify(r.checks)} drift=${r.drift}${errors.length ? ` errors: ${errors.join('; ')}` : ''}`);
        await page.close();
        continue;
      }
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
