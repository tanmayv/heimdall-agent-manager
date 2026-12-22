// ceremony-e2e.mjs: the C6.2 Enable ceremony end to end (plan
// docs/plans/c6-settings-onboarding-increments.md §4 row 6.2), against
//   - a local hub (scripts/local-hub.sh --name c35) with a throwaway enrol-ticket key,
//   - the REAL Worker code under node (local-worker.mjs: deploy/cloudflare/src/core with
//     podman as the container), and
//   - the C3.5 image (localhost/heimdall-remote-bridge:c35).
// The browser side is the panel's own code: runEnableCeremony and postWorkerEnrol
// (utils/remoteBridgeCeremony.ts), the hub endpoints (api/endpoints/remoteBridge.ts), the
// Worker origin from the build (utils/remoteWorkerOrigin.ts, built with esbuild's define
// as Vite does), drawRemoteBridgePairing, and approveRemoteBridge as the local hub's seed
// approver device (remote-approver.mjs approvePairing). Every request this process makes
// is recorded (the request log), so S can be checked against everything the hub got.
//
// Run by `scripts/remote-bridge/local-run.sh ceremony`, which starts and stops the hub and
// the Worker and passes C62_* below. Writes .run/ceremony-states.json (the panel states
// seen, for panel-shots.mjs) and .run/ceremony-results.json.
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

import { hubLogin, sessionHeaders } from '../../tests/e2e/hubOidc.mjs';
import { openSeedApprover } from '../local-runtime/approver.mjs';
import { approvePairing, ensureRecoveryKey } from './remote-approver.mjs';
import { startLocalWorker } from './local-worker.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '../..');
const env = (k) => { const v = process.env[k]; if (!v) throw new Error(`${k} is not set (run via local-run.sh ceremony)`); return v; };
const API = env('C62_API');              // the dev proxy (the browser's /api/v1)
const UI_ORIGIN = env('C62_UI_ORIGIN');  // the page's origin (CSRF, and the Worker's UI_ORIGINS)
const WORKER = env('C62_WORKER');        // the build's VITE_REMOTE_WORKER_ORIGIN
const HUB_ORIGIN = env('C62_HUB_ORIGIN'); // the hub the container dials (bound into the pairing)
const RUN = env('C62_RUN');
const KEY = env('C62_APPROVER_KEY');
const HUB_DIR = env('C62_HUB_DIR');
const CTR = process.env.C62_CONTAINER || 'c35-bridge';
const run = promisify(execFile);
const pm = (...a) => run('podman', process.env.C35_PODMAN_CONNECTION ? ['-c', process.env.C35_PODMAN_CONNECTION, ...a] : a);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ── the request log and the browser's fetch ──────────────────────────────────
// Relative /api/v1 URLs (cookieFetch in a browser) go to the dev proxy with the
// session; a request to the Worker carries the page's Origin, as a browser adds it.
const log = [];
const realFetch = globalThis.fetch;
let session = null;
let pageOrigin = UI_ORIGIN;
globalThis.fetch = async (input, init = {}) => {
  let url = String(input?.url ?? input);
  const headers = { ...(init.headers || {}) };
  if (url.startsWith('/api/v1')) {
    session ??= await hubLogin(API, '');
    url = `${API}${url}`;
    Object.assign(headers, sessionHeaders(session, UI_ORIGIN));
  } else if (url.startsWith(WORKER) || url.startsWith('http://127.0.0.1:18393')) {
    headers.Origin = pageOrigin;
  }
  const body = typeof init.body === 'string' ? init.body : '';
  log.push({ url, method: String(init.method || 'GET').toUpperCase(), headers: JSON.stringify(headers), body });
  const { credentials: _c, mode: _m, referrerPolicy: _r, ...rest } = init;
  return realFetch(url, { ...rest, headers });
};

// Production modules (loaded after the fetch shim).
const { runEnableCeremony, CeremonyError } = await import('../../src/ui/utils/remoteBridgeCeremony.ts');
const { drawRemoteBridgePairing } = await import('../../src/ui/utils/remoteBridgePairing.ts');
const api = await import('../../src/ui/api/endpoints/remoteBridge.ts');
const { importKeyring } = await import('../../src/ui/utils/vaultKeyring.ts');
const { openProviderCredential } = await import('../../src/ui/utils/vaultCrypto.ts');
const { saveClaudeCredential } = await import('../../src/ui/utils/remoteBridgeCredential.ts');

/** REMOTE_WORKER_ORIGIN as a Vite build with VITE_REMOTE_WORKER_ORIGIN=$C62_WORKER inlines it. */
async function builtWorkerOrigin() {
  const esbuild = createRequire(path.join(root, 'package.json'))('esbuild');
  const src = fs.readFileSync(path.join(root, 'src/ui/utils/remoteWorkerOrigin.ts'), 'utf8');
  const code = esbuild.transformSync(src, { loader: 'ts', format: 'esm', define: { 'import.meta.env': JSON.stringify({ VITE_REMOTE_WORKER_ORIGIN: WORKER }) } }).code;
  return (await import(`data:text/javascript,${encodeURIComponent(code)}`)).REMOTE_WORKER_ORIGIN;
}
const WORKER_FROM_BUILD = await builtWorkerOrigin();

const hubLog = () => fs.readFileSync(path.join(HUB_DIR, 'logs/hub.log'), 'utf8');
const db = async (sql) => (await run('sqlite3', ['-readonly', path.join(HUB_DIR, 'hub.db'), sql])).stdout.trim();
async function containerRunning() {
  try { return (await pm('inspect', '-f', '{{.State.Running}}', CTR)).stdout.trim() === 'true'; } catch { return false; }
}
async function waitFor(what, fn, ms = 90_000) {
  for (const deadline = Date.now() + ms; ; await sleep(500)) {
    const v = await fn();
    if (v) return v;
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
  }
}

// The panel states the run went through, for the screenshots.
const states = [];
const snapshot = async (name, extra = {}) => { states.push({ name, status: await api.fetchRemoteBridgeStatus(), ...extra }); };
const results = [];
after(() => {
  fs.writeFileSync(path.join(RUN, 'ceremony-states.json'), JSON.stringify({ workerOrigin: WORKER_FROM_BUILD, states }, null, 2));
  fs.writeFileSync(path.join(RUN, 'ceremony-results.json'), JSON.stringify(results, null, 2));
});

let owner = '';
/** A ticket the hub did not mint (the hub's own key unless `key` is given): no destroy first. */
function mintTicket({ key = fs.readFileSync(path.join(RUN, 'ticket-key.pem'), 'utf8'), aud = WORKER } = {}) {
  const payload = Buffer.from(JSON.stringify({ v: 1, aud, owner, bridge_slot: 'default', exp: Math.floor(Date.now() / 1000) + 300, nonce: crypto.randomBytes(18).toString('base64url') })).toString('base64url');
  const sig = crypto.sign('sha256', Buffer.from(`heimdall-enrol-ticket-v1.${payload}`), { key, dsaEncoding: 'ieee-p1363' }).toString('base64url');
  return `${payload}.${sig}`;
}

/** The panel's ceremony with the production deps; `over` replaces some of them. */
function ceremony(over = {}) {
  const steps = [];
  const answers = [];
  const deps = {
    workerOrigin: WORKER_FROM_BUILD, hubOrigin: HUB_ORIGIN, label: 'Cloud bridge',
    enable: async () => { const a = await api.enableRemoteBridge(); answers.push(a); return a; },
    cancel: api.disableRemoteBridge,
    drawPairing: drawRemoteBridgePairing,
    approve: (pairing, label, target, signal) => approvePairing({ api: API, key: KEY, pairing, label, target, signal }),
    onStep: (s) => steps.push(s),
    ...over,
  };
  return { deps, steps, answers };
}

test('setup: the owner has a recovery key (REQ-CLD-13) and the hub has a cloud bridge service', async () => {
  const ap = await openSeedApprover({ api: API, key: KEY });
  try {
    owner = ap.userId;
    let st = await api.fetchRemoteBridgeStatus();
    assert.equal(st.workerConfigured, true, 'the hub has the Worker URL, key and ticket key');
    if (!st.recoveryOk) {
      await ensureRecoveryKey({ api: API, key: KEY });
      st = await api.fetchRemoteBridgeStatus();
    }
    assert.equal(st.recoveryOk, true);
    assert.equal(st.state, 'disabled');
    await snapshot('off');
  } finally {
    ap.keyringBytes.fill(0);
  }
});

let first = null;
test('enable ceremony end to end (test hub + C3.5 harness)', async () => {
  assert.equal(WORKER_FROM_BUILD, WORKER, 'Worker origin comes from the build');
  const c = ceremony({ onStep: async (s) => { c.steps.push(s); if (s !== 'done') states.push({ name: `enrolling-${s}`, status: null, step: s }); } });
  const t0 = Date.now();
  const out = await runEnableCeremony(c.deps);
  assert.match(out.bridgeId, /^brg_/);
  assert.deepEqual(c.steps, ['ticket', 'starting', 'approving', 'done']);
  assert.equal(c.answers.length, 1);
  assert.equal(c.answers[0].attachBridgeId, '', 'a first enrolment names no bridge');
  const st = await waitFor('the record to name the enrolled bridge', async () => {
    const s = await api.fetchRemoteBridgeStatus();
    return ['sleeping', 'connected'].includes(s.state) && s.bridgeId === out.bridgeId ? s : null;
  });
  assert.equal(await containerRunning(), true, 'the Worker started the container');
  await waitFor('the bridge hello', async () => ((await pm('logs', CTR)).stderr + (await pm('logs', CTR)).stdout).includes('bridge hub runtime ready'));
  assert.equal(await db(`select kind from bridges where bridge_id = '${out.bridgeId}'`), 'remote');
  const enrol = log.filter((r) => r.url === `${WORKER}/v1/enrol`);
  assert.equal(enrol.length, 1, 'one POST /v1/enrol to the build origin');
  const workerEvents = fs.readFileSync(path.join(RUN, 'worker-events.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
  assert.ok(workerEvents.some((e) => e.path === '/v1/enrol' && e.method === 'POST' && e.status === 200 && e.origin === UI_ORIGIN));
  first = { ...out, nonce: c.answers[0].nonce, code: JSON.parse(enrol[0].body).code, ms: Date.now() - t0 };
  results.push({ test: 'enable ceremony end to end', bridge: out.bridgeId, state: st.state, ms: first.ms });
  await snapshot(st.state === 'connected' ? 'connected' : 'sleeping');
});

test('S is never sent to the hub (request log)', async () => {
  assert.ok(first, 'needs the end-to-end ceremony');
  const S = first.code;
  assert.match(S, /^[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{2}$/);
  const toHub = log.filter((r) => r.url.startsWith(API) || r.url.includes(':18381'));
  assert.ok(toHub.length > 5, 'the log has the hub traffic');
  for (const spelling of [S, S.replace(/-/g, ''), S.toLowerCase()]) {
    for (const r of toHub) assert.ok(!`${r.url} ${r.headers} ${r.body}`.includes(spelling), `S reached the hub: ${r.method} ${r.url}`);
    assert.ok(!hubLog().includes(spelling), 'S in the hub log');
  }
  const approve = toHub.filter((r) => r.url.endsWith('/api/v1/device/approve')).map((r) => JSON.parse(r.body));
  assert.equal(approve.length, 1);
  assert.equal(approve[0].enrol_nonce, first.nonce, 'the approval carries the Enable nonce');
  assert.equal(approve[0].new_bridge_label, 'Cloud bridge');
  // The one-use ticket was handed to the Worker only, and the hub never logged it.
  const ticket = JSON.parse(log.find((r) => r.url === `${WORKER}/v1/enrol`).body).ticket;
  assert.ok(!hubLog().includes(ticket));
  results.push({ test: 'S is never sent to the hub', hubRequests: toHub.length });
});

test('API key sealed in the browser; the hub stores only the envelope; remove deletes it', async () => {
  const secret = `sk-ant-api03-C62-e2e-${crypto.randomBytes(12).toString('hex')}`;
  const ap = await openSeedApprover({ api: API, key: KEY });
  let keyring;
  try { keyring = await importKeyring(Uint8Array.from(ap.keyringBytes), owner); } finally { ap.keyringBytes.fill(0); }
  await snapshot('credential-empty');
  const saved = await saveClaudeCredential({ secret, kind: 'api_key', ownerUserId: owner, keyring });
  assert.equal(saved.kind, 'api_key');
  const st = await api.fetchRemoteBridgeStatus();
  assert.equal(st.credential?.kind, 'api_key');
  const row = await db(`select kind || '|' || envelope from provider_credentials where owner_user_id = '${owner}'`);
  const envelope = row.slice('api_key|'.length);
  assert.match(envelope, /^vault:v2:[0-9a-f]{16}:e\d+:/, 'the hub stores a sealed v2 token');
  assert.equal(await openProviderCredential(envelope, owner, 'claude', 'api_key', keyring), secret, 'the vault keyring opens it');
  const dump = (await run('sqlite3', ['-readonly', path.join(HUB_DIR, 'hub.db'), '.dump'], { maxBuffer: 256 * 1024 * 1024 })).stdout;
  assert.ok(!dump.includes(secret), 'the plaintext is nowhere in the hub database');
  assert.ok(!hubLog().includes(secret), 'the plaintext is not in the hub log');
  assert.ok(!hubLog().includes(envelope), 'the envelope is not logged either');
  for (const r of log) assert.ok(!`${r.url} ${r.body}`.includes(secret), `the plaintext was sent: ${r.method} ${r.url}`);
  await snapshot('credential-saved');
  assert.equal(await api.deleteProviderCredential(), true);
  assert.equal(await db(`select count(*) from provider_credentials where owner_user_id = '${owner}'`), '0');
  assert.equal((await api.fetchRemoteBridgeStatus()).credential, null);
  results.push({ test: 'API key sealed; envelope only; remove deletes it', envelopeChars: envelope.length });
});

test('disable destroys the container and turns the bridge off', async () => {
  await snapshot('disable-confirm');
  const st = await api.disableRemoteBridge();
  assert.equal(st.state, 'disabled');
  assert.equal(st.bridgeId, first.bridgeId, 'Disable keeps the bridges row, so re-enable is an attach');
  assert.equal(await containerRunning(), false, 'no container after Disable');
  await snapshot('off-after-disable');
});

test('a cancelled ceremony leaves no container running', async () => {
  const abort = new AbortController();
  const c = ceremony({
    signal: abort.signal,
    onStep: (s) => {
      c.steps.push(s);
      // Cancel once the Worker has started the container (as the user's Cancel would).
      if (s === 'approving') void waitFor('the started container', containerRunning, 30_000).then(() => abort.abort(), () => abort.abort());
    },
  });
  await assert.rejects(runEnableCeremony(c.deps), (e) => e instanceof CeremonyError && e.kind === 'cancelled');
  assert.equal(c.answers[0].attachBridgeId, first.bridgeId, 're-enable attaches to the same bridge');
  assert.equal(await containerRunning(), false, 'no container after cancel');
  const st = await api.fetchRemoteBridgeStatus();
  assert.equal(st.state, 'disabled');
  assert.equal(st.enrolment, null, 'the Enable marker is cleared');
  assert.equal(log.filter((r) => r.url.endsWith('/api/v1/device/approve') && r.body.includes(c.answers[0].nonce)).length, 0, 'nothing was approved');
  results.push({ test: 'a cancelled ceremony leaves no container running' });
});

test('409 container_active, 401 invalid_ticket, 400, 500 and a CORS refusal map to their states (real Worker code)', async () => {
  const fail = async (name, over, kind) => {
    const c = ceremony(over);
    await assert.rejects(runEnableCeremony(c.deps), (e) => e instanceof CeremonyError && e.kind === kind, name);
    assert.equal(await containerRunning(), false, `${name}: no container left running`);
    states.push({ name: `failure-${kind}`, status: null, failure: kind });
    return c;
  };
  const selfMinted = () => async () => ({ ticket: mintTicket(), nonce: 'n', attachBridgeId: '' });

  // 409 container_active: a container the hub did not destroy is running (started with a
  // ticket the hub's Enable did not mint); twice -> busy. The ceremony's cancel destroys it.
  const startStray = async () => {
    const p = await drawRemoteBridgePairing(HUB_ORIGIN);
    const r = await fetch(`${WORKER}/v1/enrol`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ ticket: mintTicket(), code: p.code, pair_salt: p.pairSalt }) });
    assert.equal(r.status, 200);
    await waitFor('the stray container', containerRunning, 30_000);
  };
  await startStray();
  await fail('409 twice', { enable: selfMinted() }, 'busy');
  // 409 once: the second ticket comes from the hub's Enable, which destroys the container first.
  await startStray();
  let calls = 0;
  const c409 = ceremony({ approve: async () => { throw new Error('stop here'); } });
  c409.deps.enable = async () => { calls += 1; return calls === 1 ? { ticket: mintTicket(), nonce: 'n', attachBridgeId: '' } : api.enableRemoteBridge(); };
  await assert.rejects(runEnableCeremony(c409.deps), (e) => e.kind === 'approval_failed');
  const enrols = fs.readFileSync(path.join(RUN, 'worker-events.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l)).filter((e) => e.path === '/v1/enrol').slice(-2);
  assert.deepEqual(enrols.map((e) => [e.status, e.error]), [[409, 'container_active'], [200, null]], 'after 409 the hub destroyed the container and the retry was accepted');
  assert.equal(await containerRunning(), false);

  // 401 invalid_ticket: a ticket signed with another key.
  const other = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' }).privateKey.export({ type: 'pkcs8', format: 'pem' });
  await fail('401', { enable: async () => ({ ticket: mintTicket({ key: other }), nonce: 'n', attachBridgeId: '' }) }, 'expired');
  // 400 bad_request: a malformed body.
  await fail('400', { enable: selfMinted(), drawPairing: async (o) => { const p = await drawRemoteBridgePairing(o); return { ...p, code: p.code.toLowerCase() }; } }, 'bad_request');
  // 500 internal: a Worker with no ticket key answers 500; the one retry gets 500 again.
  const broken = await startLocalWorker({
    port: 18393, workerOrigin: 'http://127.0.0.1:18393', containerOrigin: 'http://host.containers.internal:18393', hubUrl: HUB_ORIGIN,
    hubKeyFile: path.join(RUN, 'worker-key'), stateKeyFile: path.join(RUN, 'worker-state-key'), ticketKeyFile: '', uiOrigins: UI_ORIGIN,
    image: 'unused', name: 'c62-unused', seccomp: '/dev/null', runDir: RUN,
  });
  try {
    const c500 = await fail('500 twice', { enable: selfMinted(), workerOrigin: 'http://127.0.0.1:18393' }, 'service_failed');
    assert.deepEqual(c500.steps, ['ticket', 'starting', 'ticket', 'starting']);
  } finally {
    await broken.close();
  }
  // CORS: the page's origin is not in UI_ORIGINS. The Worker refuses the preflight and the
  // POST with 403 (a browser reports it as a network error); both map to unreachable.
  pageOrigin = 'https://not-allowed.example.test';
  try {
    const pre = await fetch(`${WORKER}/v1/enrol`, { method: 'OPTIONS' });
    assert.equal(pre.status, 403);
    assert.equal(pre.headers.get('access-control-allow-origin'), null, 'no CORS grant for that origin');
    await fail('CORS', { enable: selfMinted() }, 'unreachable');
  } finally {
    pageOrigin = UI_ORIGIN;
  }
  results.push({ test: 'Worker answers mapped against the real Worker code' });
  await snapshot('off-final');
});
