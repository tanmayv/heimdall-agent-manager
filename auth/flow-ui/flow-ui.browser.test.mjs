/*
 * End-to-end: the deployed index.html in headless Chromium against a MOCK flow executor that
 * replays the challenge sequences Authentik 2025.12.4 sends for the brolabs login and invite
 * flows (identification with sources, the invite choice prompt, redirect challenges, and
 * stages / fields the page cannot draw).
 *
 * Run: node --test flow-ui.browser.test.mjs
 * Needs a Chromium on PATH (chromium, chromium-browser, google-chrome) or in $CHROMIUM; the
 * tests are skipped without one. No network: every host except 127.0.0.1 is unresolvable, and
 * requests to the landing page (https://www.ninjy.ai/) are answered by CDP Fetch interception.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const CHROME = [process.env.CHROMIUM, 'chromium', 'chromium-browser', 'google-chrome']
  .find((c) => c && spawnSync(c, ['--version'], { stdio: 'ignore' }).status === 0);
const skip = CHROME ? false : 'no Chromium found (set $CHROMIUM)';

const PAGE = readFileSync(new URL('./index.html', import.meta.url));
const INVITE = 'brolabs-invite-enrollment';
const LANDING = 'https://www.ninjy.ai/';
const LANDING_QUERY = `next=${encodeURIComponent('/heimdall-login/?landing=1')}`;
const LOGIN = 'default-authentication-flow';

// ---- Challenge fixtures (shapes from authentik/stages/*/stage.py at 2025.12.4) ---------------
const redirect = (to) => ({ component: 'xak-flow-redirect', to });
const flowInfo = (title) => ({ title, layout: 'stacked', cancel_url: '/flows/-/cancel/' });
const identification = (sources) => ({
  component: 'ak-stage-identification', flow_info: flowInfo('Welcome to Heimdall'),
  user_fields: ['username', 'email'], password_fields: false, show_source_labels: false, sources,
});
const SOURCES = [
  { name: 'GitHub', icon_url: '/static/authentik/sources/github.svg', promoted: false, challenge: redirect('/source/oauth/login/github/') },
  { name: 'Google', icon_url: '/static/authentik/sources/google.svg', promoted: false, challenge: redirect('/source/oauth/login/google/') },
];
const prompt = (fields) => ({ component: 'ak-stage-prompt', flow_info: flowInfo('You have been invited to Brolabs'), fields });
const field = (o) => ({ required: true, placeholder: '', initial_value: '', sub_text: '', choices: null, order: 0, ...o });
const CHOICE = prompt([field({
  field_key: 'brolabs_signup_method', label: 'How do you want to sign in?', type: 'radio-button-group',
  initial_value: 'password',
  choices: [{ value: 'password', label: 'Username and password' }, { value: 'github', label: 'GitHub' }, { value: 'google', label: 'Google' }],
})]);
const CREDENTIALS = prompt([
  field({ field_key: 'username', label: 'Username', type: 'username', order: 0 }),
  field({ field_key: 'password', label: 'Password', type: 'password', order: 1 }),
  field({ field_key: 'password_repeat', label: 'Password (repeat)', type: 'password', order: 2 }),
]);

// ---- Mock origin ------------------------------------------------------------------------------
// `script(slug, method, body)` returns the next challenge; every request is logged.
let script = () => ({ component: 'ak-stage-access-denied' });
const log = [];
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (d) => { body += d; });
  req.on('end', () => {
    const u = new URL(req.url, 'http://x');
    const entry = { method: req.method, path: u.pathname, search: u.search, query: u.searchParams.get('query'),
      body: body ? JSON.parse(body) : null };
    log.push(entry);
    const ex = u.pathname.match(/^\/heimdall-login\/api\/v3\/flows\/executor\/([^/]+)\/$/);
    if (u.pathname === '/heimdall-login/') {
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' }).end(PAGE);
    } else if (ex) {
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(script(ex[1], req.method, entry.body)));
    } else {
      // Provider login, stock UI, authorize: a page that only says where we are.
      res.writeHead(200, { 'Content-Type': 'text/html' }).end(`<title>landed</title><p id="landed">${u.pathname}</p>`);
    }
  });
});

// ---- Minimal CDP client -------------------------------------------------------------------
let chrome, profile, ws, session, origin;
let nextId = 1;
const pending = new Map();
function send(method, params = {}, sessionId = session) {
  const id = nextId++;
  ws.send(JSON.stringify({ id, method, params, ...(sessionId && { sessionId }) }));
  return new Promise((resolve, reject) => pending.set(id, { resolve, reject }));
}
async function evaluate(expression) {
  const r = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(`${expression}: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
  return r.result.value;
}
async function waitFor(expression, what, ms = 5000) {
  const until = Date.now() + ms;
  for (;;) {
    let v;
    try { v = await evaluate(expression); } catch { /* page mid-navigation */ }
    if (v) return v;
    if (Date.now() > until) throw new Error(`timed out waiting for ${what}`);
    await new Promise((r) => setTimeout(r, 50));
  }
}
async function open(query) {
  log.length = 0;
  await send('Page.navigate', { url: `${origin}/heimdall-login/${query}` });
  await waitFor(`location.pathname === '/heimdall-login/' && !!document.querySelector('#card form, #card a, #card h2')`, 'a rendered stage');
}
const landedOn = (path) => waitFor(`document.getElementById('landed')?.textContent === ${JSON.stringify(path)}`, `navigation to ${path}`);
const executorCalls = () => log.filter((e) => e.path.includes('/flows/executor/'));

test.before(async () => {
  if (skip) return;
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  origin = `http://127.0.0.1:${server.address().port}`;
  profile = mkdtempSync(join(tmpdir(), 'flow-ui-chrome-'));
  chrome = spawn(CHROME, ['--headless=new', '--remote-debugging-port=0', `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--disable-gpu',
    '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
  const wsUrl = await new Promise((resolve, reject) => {
    let err = '';
    const t = setTimeout(() => reject(new Error(`Chromium did not start: ${err}`)), 20000);
    chrome.stderr.on('data', (d) => {
      err += d;
      const m = err.match(/DevTools listening on (ws:\/\/\S+)/);
      if (m) { clearTimeout(t); resolve(m[1]); }
    });
  });
  ws = new WebSocket(wsUrl);
  await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
  ws.onmessage = (ev) => {
    const msg = JSON.parse(ev.data);
    if (msg.method === 'Fetch.requestPaused') {
      // The landing page lives on another origin: answer it here, marked like the mock pages.
      log.push({ method: msg.params.request.method, path: msg.params.request.url, search: '', query: null, body: null });
      const html = `<title>landed</title><p id="landed">${msg.params.request.url}</p>`;
      send('Fetch.fulfillRequest', { requestId: msg.params.requestId, responseCode: 200,
        responseHeaders: [{ name: 'Content-Type', value: 'text/html' }],
        body: Buffer.from(html).toString('base64') }, msg.sessionId);
      return;
    }
    const p = msg.id && pending.get(msg.id);
    if (!p) return;
    pending.delete(msg.id);
    if (msg.error) p.reject(new Error(msg.error.message)); else p.resolve(msg.result);
  };
  const { targetId } = await send('Target.createTarget', { url: 'about:blank' }, null);
  ({ sessionId: session } = await send('Target.attachToTarget', { targetId, flatten: true }, null));
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Fetch.enable', { patterns: [{ urlPattern: `${LANDING}*` }] });
});

test.after(async () => {
  ws?.close();
  if (chrome && chrome.exitCode === null) {
    // Chromium keeps writing its profile until it has exited; remove it only after that.
    const exited = new Promise((r) => chrome.once('exit', r));
    chrome.kill();
    await exited;
  }
  server.close();
  if (profile) rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
});

test('login: one button per source; a click follows the source redirect', { skip }, async () => {
  script = () => identification(SOURCES);
  await open('?next=%2Fapplication%2Fo%2Fauthorize%2F%3Fclient_id%3Dabc');
  const labels = await evaluate(`[...document.querySelectorAll('.sso button')].map((b) => [b.textContent, b.disabled, !!b.querySelector('svg')])`);
  assert.deepEqual(labels, [['GitHub', false, true], ['Google', false, true]]);
  assert.equal(await evaluate(`document.getElementById('card').textContent.includes('SSO coming soon')`), false);
  assert.equal(await evaluate(`!!document.querySelector('#uid')`), true, 'password form still shown');
  await evaluate(`document.querySelector('[data-debug-id=flow-login-source-github]').click()`);
  await landedOn('/source/oauth/login/github/');
});

test('login: password path unchanged (identification -> password -> redirect)', { skip }, async () => {
  script = (_slug, method, body) => {
    if (method === 'GET') return identification(SOURCES);
    if (body.component === 'ak-stage-identification') return { component: 'ak-stage-password', flow_info: flowInfo('Welcome'), pending_user: body.uid_field };
    return redirect('/application/o/authorize/?client_id=abc');
  };
  await open('');
  await evaluate(`document.querySelector('#uid').value = 'alice'; document.querySelector('#card form').requestSubmit()`);
  await waitFor(`!!document.querySelector('#pw')`, 'password stage');
  await evaluate(`document.querySelector('#pw').value = 's3cret'; document.querySelector('#card form').requestSubmit()`);
  await landedOn('/application/o/authorize/');
  const posts = executorCalls().filter((e) => e.method === 'POST').map((e) => e.body);
  assert.deepEqual(posts, [
    { component: 'ak-stage-identification', uid_field: 'alice' },
    { component: 'ak-stage-password', password: 's3cret' },
  ]);
  assert.ok(executorCalls().every((e) => e.path === `/heimdall-login/api/v3/flows/executor/${LOGIN}/`));
  // No app `next` on the page: Authentik is given the landing next instead.
  assert.ok(executorCalls().every((e) => e.query === LANDING_QUERY), JSON.stringify(executorCalls().map((e) => e.query)));
});

test('login: an app next reaches the executor verbatim, no landing next added', { skip }, async () => {
  script = () => identification(SOURCES);
  await open('?next=%2Fapplication%2Fo%2Fauthorize%2F%3Fclient_id%3Dabc');
  assert.deepEqual(executorCalls().map((e) => e.query), ['next=%2Fapplication%2Fo%2Fauthorize%2F%3Fclient_id%3Dabc']);
});

test('login without next: the flow ending on the landing next goes to the Ninjy home page', { skip }, async () => {
  script = (_slug, method) => (method === 'GET' ? identification(SOURCES) : redirect('/heimdall-login/?landing=1'));
  await open('');
  await evaluate(`document.querySelector('#uid').value = 'alice'; document.querySelector('#card form').requestSubmit()`);
  await landedOn(LANDING);
});

test('login without next: a root redirect (session lost its next) also lands on the Ninjy home page', { skip }, async () => {
  script = (_slug, method) => (method === 'GET' ? identification(SOURCES) : redirect('/if/user/'));
  await open('');
  await evaluate(`document.querySelector('#uid').value = 'alice'; document.querySelector('#card form').requestSubmit()`);
  await landedOn(LANDING);
});

test('login with an app next of /if/admin/: the root redirect is still followed', { skip }, async () => {
  script = (_slug, method) => (method === 'GET' ? identification(SOURCES) : redirect('/if/admin/'));
  await open('?next=%2Fif%2Fadmin%2F');
  await evaluate(`document.querySelector('#uid').value = 'alice'; document.querySelector('#card form').requestSubmit()`);
  await landedOn('/if/admin/');
});

test('landing bounce: /heimdall-login/?landing=1 (where a GitHub/Google sign-in ends) goes home without calling the executor', { skip }, async () => {
  script = () => identification(SOURCES);
  log.length = 0;
  await send('Page.navigate', { url: `${origin}/heimdall-login/?landing=1` });
  await landedOn(LANDING);
  assert.deepEqual(executorCalls(), []);
});

test('login: sources the page cannot drive get a stock-page link, never a button', { skip }, async () => {
  script = () => identification([SOURCES[0],
    { name: 'Plex', challenge: { component: 'ak-source-plex', client_id: 'x', slug: 'plex' } },
    { name: 'Evil', challenge: redirect('https://evil.example/') }]);
  await open('?next=%2Fx');
  assert.deepEqual(await evaluate(`[...document.querySelectorAll('.sso button')].map((b) => b.textContent)`), ['GitHub']);
  assert.equal(await evaluate(`[...document.querySelectorAll('#sso-block a')].map((a) => a.getAttribute('href')).join()`),
    `/if/flow/${LOGIN}/?next=%2Fx&stock=1`);
});

test('login: no sources keeps the disabled placeholders', { skip }, async () => {
  script = () => identification([]);
  await open('');
  assert.deepEqual(await evaluate(`[...document.querySelectorAll('.sso button')].map((b) => b.disabled)`), [true, true]);
  assert.equal(await evaluate(`document.getElementById('card').textContent.includes('SSO coming soon')`), true);
});

test('invite: choosing GitHub follows the redirect stage to the provider; itoken kept', { skip }, async () => {
  script = (_slug, method, body) => {
    if (method === 'GET') return CHOICE;
    return body.brolabs_signup_method === 'github' ? redirect('/source/oauth/login/github/') : CREDENTIALS;
  };
  await open(`?flow=${INVITE}&itoken=tok123`);
  const radios = await evaluate(`[...document.querySelectorAll('input[type=radio]')].map((r) => [r.value, r.checked, r.closest('label').textContent])`);
  assert.deepEqual(radios, [['password', true, 'Username and password'], ['github', false, 'GitHub'], ['google', false, 'Google']]);
  await evaluate(`document.querySelector('input[value=github]').click(); document.querySelector('#card form').requestSubmit()`);
  await landedOn('/source/oauth/login/github/');
  const calls = executorCalls();
  assert.deepEqual(calls.map((e) => e.method), ['GET', 'POST']);
  assert.deepEqual(calls[1].body, { component: 'ak-stage-prompt', brolabs_signup_method: 'github' });
  for (const e of calls) {
    assert.equal(e.path, `/heimdall-login/api/v3/flows/executor/${INVITE}/`);
    // itoken verbatim; the landing next rides along so the provider round trip ends at home.
    assert.equal(e.query, `itoken=tok123&${LANDING_QUERY}`);
  }
});

test('invite: choosing Google goes to Google', { skip }, async () => {
  script = (_slug, method, body) => (method === 'GET' ? CHOICE
    : body.brolabs_signup_method === 'google' ? redirect('/source/oauth/login/google/') : CREDENTIALS);
  await open(`?flow=${INVITE}&itoken=tok123`);
  await evaluate(`document.querySelector('input[value=google]').click(); document.querySelector('#card form').requestSubmit()`);
  await landedOn('/source/oauth/login/google/');
});

test('invite: default choice continues the username/password path', { skip }, async () => {
  script = (_slug, method, body) => (method === 'GET' ? CHOICE
    : body.brolabs_signup_method === 'password' ? CREDENTIALS : redirect('/wrong/'));
  await open(`?flow=${INVITE}&itoken=tok123`);
  await evaluate(`document.querySelector('#card form').requestSubmit()`);
  await waitFor(`!!document.querySelector('#f-password_repeat')`, 'credentials prompt');
  assert.deepEqual(await evaluate(`[...document.querySelectorAll('#card input')].map((i) => i.id + ':' + i.type)`),
    ['f-username:text', 'f-password:password', 'f-password_repeat:password']);
  assert.deepEqual(executorCalls()[1].body, { component: 'ak-stage-prompt', brolabs_signup_method: 'password' });
});

test('unknown stage falls back to the same flow with ?stock=1 (itoken kept)', { skip }, async () => {
  script = () => ({ component: 'ak-stage-captcha', flow_info: flowInfo('x') });
  await open(`?flow=${INVITE}&itoken=tok123`);
  const href = await waitFor(`document.querySelector('[data-debug-id=flow-stock-fallback]')?.getAttribute('href')`, 'fallback link');
  assert.equal(href, `/if/flow/${INVITE}/?itoken=tok123&stock=1`);
  await evaluate(`document.querySelector('[data-debug-id=flow-stock-fallback]').click()`);
  await landedOn(`/if/flow/${INVITE}/`);
  assert.equal(log.at(-1).search, '?itoken=tok123&stock=1');
});

test('prompt with a field type the page cannot draw falls back too', { skip }, async () => {
  script = () => prompt([field({ field_key: 'avatar', label: 'Avatar', type: 'file' })]);
  await open(`?flow=${INVITE}&itoken=tok123`);
  assert.equal(await evaluate(`document.querySelector('[data-debug-id=flow-stock-fallback]')?.getAttribute('href')`),
    `/if/flow/${INVITE}/?itoken=tok123&stock=1`);
  assert.equal(await evaluate(`!!document.querySelector('#card form')`), false);
});
