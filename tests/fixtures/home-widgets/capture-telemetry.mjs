// Visual evidence for the telemetry-backed Home widgets (Activity, Uptime, Recall health, Token usage):
// every /me/widgets/* state at desktop and phone widths, through the production endpoints
// and adapters against the fixture fetch boundary in main.tsx. No Hub is contacted.
//
//   HOME_CHROMIUM=/path/to/chrome node tests/fixtures/home-widgets/capture-telemetry.mjs <output-dir>
import fs from 'node:fs/promises';
import path from 'node:path';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import WebSocket from 'ws';

const output = path.resolve(process.argv[2] || '');
assert.ok(process.argv[2] && process.env.HOME_CHROMIUM, 'output dir and HOME_CHROMIUM required');
const uiPort = Number(process.env.HOME_UI_PORT || 5198), cdpPort = Number(process.env.HOME_CDP_PORT || 9339);
const origin = `http://127.0.0.1:${uiPort}`;
const sizes = [{ width: 1280, height: 860 }, { width: 390, height: 844 }];
const states = ['live', 'opted-out', 'empty', 'waiting', 'error'];
// What each state must show; a capture that does not match fails the run.
const expect = {
  live: { recall: /Ready.*Recall p50 \/ p95.*Hints cited.*Index.*Worker memory.*Messages.*New hint.*Found but not sent.*Tasks.*Prior work attached/s, grafana: true, uptime: /Connected/, activity: /tasks completed|Tasks completed/i, 'token-usage': /All bridges.*24 h.*Claude Code.*Codex.*Estimate.*Total/s },
  'opted-out': { recall: /Telemetry is off for this bridge/, grafana: false, uptime: /Connected/, activity: /tasks completed|Tasks completed/i, 'token-usage': /Telemetry is off for every bridge/ },
  empty: { recall: /No bridges yet/, grafana: false, uptime: /No bridges yet/, activity: /./, 'token-usage': /No bridges yet/ },
  waiting: { recall: /Waiting for the first 30-minute window/, grafana: false, uptime: /Connected/, activity: /./, 'token-usage': /No token usage yet in the last 24 hours/ },
  error: { recall: /Unable to load recall health/, grafana: false, uptime: /Unable to load|Controlled widget failure/, activity: /Unable to load|Controlled widget failure/, 'token-usage': /Unable to load|Controlled widget failure/ },
};
await fs.mkdir(output, { recursive: true });
const children = [], errors = [], reports = [];
const start = (command, args, env = process.env) => {
  const child = spawn(command, args, { env, stdio: ['ignore', 'pipe', 'pipe'] });
  const log = []; child.stdout.on('data', (d) => log.push(d)); child.stderr.on('data', (d) => log.push(d));
  children.push({ child, log }); return child;
};
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function ready(url) {
  for (let i = 0; i < 300; i++) { try { if ((await fetch(url)).ok) return; } catch {} await wait(100); }
  throw new Error('not ready: ' + url + '\n' + children.map((c) => Buffer.concat(c.log).toString().slice(-2000)).join('\n'));
}
try {
  start(process.execPath, ['node_modules/vite/bin/vite.js', '--config', 'tests/fixtures/home-widgets/vite.integration.config.mjs'],
    { ...process.env, HOME_UI_PORT: String(uiPort), HOME_VITE_CACHE: path.join(output, '.vite-cache') });
  await ready(origin + '/tests/fixtures/home-widgets/main.tsx');
  start(process.env.HOME_CHROMIUM, ['--headless=new', '--no-sandbox', '--disable-gpu', '--hide-scrollbars', '--remote-debugging-address=127.0.0.1',
    `--remote-debugging-port=${cdpPort}`, `--user-data-dir=${path.join(output, '.chromium-profile')}`, 'about:blank']);
  await ready(`http://127.0.0.1:${cdpPort}/json/version`);
  const tab = await (await fetch(`http://127.0.0.1:${cdpPort}/json/new?about:blank`, { method: 'PUT' })).json();
  const ws = new WebSocket(tab.webSocketDebuggerUrl);
  await new Promise((resolve) => ws.once('open', resolve));
  let sequence = 0; const pending = new Map();
  ws.on('message', (raw) => {
    const message = JSON.parse(raw);
    if (message.id && pending.has(message.id)) { const r = pending.get(message.id); pending.delete(message.id); message.error ? r.reject(new Error(JSON.stringify(message.error))) : r.resolve(message.result); }
    if (message.method === 'Runtime.exceptionThrown') errors.push(message.params.exceptionDetails.exception?.description || message.params.exceptionDetails.text);
  });
  const call = (method, params = {}) => new Promise((resolve, reject) => { const id = ++sequence; pending.set(id, { resolve, reject }); ws.send(JSON.stringify({ id, method, params })); });
  const evaluate = async (expression) => {
    const result = await call('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.exception?.description || result.exceptionDetails.text);
    return result.result.value;
  };
  await call('Page.enable'); await call('Runtime.enable');
  for (const { width, height } of sizes) {
    await call('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: width < 768 });
    for (const state of states) {
      await call('Page.navigate', { url: `${origin}/tests/fixtures/home-widgets/index.html?matrix&show-activity&widget-state=${state}` });
      let text;
      for (let i = 0; i < 100; i++) {
        text = await evaluate(`(() => { const m = document.querySelector('[data-debug-id="home-widget-matrix"]'); return m && !m.querySelector('[aria-busy="true"]') ? Object.fromEntries(['activity','uptime','recall','token-usage'].map((id) => [id, document.querySelector('[data-debug-id="home-widget-' + id + '"]')?.textContent || ''])) : null; })()`);
        if (text) break; await wait(100);
      }
      assert.ok(text, `${state}@${width}: widgets did not settle`);
      await evaluate('document.fonts.ready'); await wait(200);
      const grafana = await evaluate(`document.querySelector('[data-debug-id="home-recall-grafana"]')?.getAttribute('href') || ''`);
      for (const id of ['activity', 'uptime', 'recall', 'token-usage']) assert.match(text[id], expect[state][id], `${state}@${width}: ${id}`);
      assert.equal(Boolean(grafana), expect[state].grafana, `${state}@${width}: Grafana link`);
      const overflow = await evaluate('document.documentElement.scrollWidth - window.innerWidth');
      assert.ok(overflow <= 0, `${state}@${width}: horizontal overflow ${overflow}px`);
      const { contentSize } = await call('Page.getLayoutMetrics');
      const shot = await call('Page.captureScreenshot', { format: 'png', captureBeyondViewport: true, clip: { x: 0, y: 0, width, height: Math.max(height, Math.ceil(contentSize.height)), scale: 1 } });
      const file = `${state}-${width}x${height}.png`;
      await fs.writeFile(path.join(output, file), Buffer.from(shot.data, 'base64'));
      reports.push({ state, width, height, file, grafana });
    }
  }
  assert.deepEqual(errors, []);
  await fs.writeFile(path.join(output, 'report.json'), JSON.stringify({ result: 'PASS', reports }, null, 2));
  console.log(JSON.stringify({ result: 'PASS', captures: reports.length }));
} catch (error) {
  await fs.writeFile(path.join(output, 'report.json'), JSON.stringify({ result: 'FAIL', error: String(error), errors, reports }, null, 2));
  console.error(error); process.exitCode = 1;
} finally {
  for (const { child } of children) child.kill('SIGTERM');
}
