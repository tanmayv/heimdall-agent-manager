// dev-auto-pair.mjs — DEV ONLY. Pairs the browser that opens a LOCAL dev UI with the
// local hub's seed approver, so nobody has to run `local-hub.sh approve-device --code`.
//
// Why this exists: a local hub's vault is rooted by its seed approver
// (scripts/local-runtime/approver.mjs, created by local-hub.sh), so every browser is
// a new device that must be paired. The pairing code is generated in the browser and
// never leaves it, by design. A UI built with VITE_HEIMDALL_LOCAL_AUTO_PAIR=1 hands
// that code to the dev server it was loaded from (POST /_dev/auto-pair), and this
// handler approves it with the seed approver — the same approval the CLI performs.
//
// Enabled only when the dev server is started with HEIMDALL_LOCAL_AUTO_PAIR_HUB_DIR
// (a local-hub.sh instance directory). Never served by the hub, the dev proxy or a
// production build. It refuses non-loopback peers, non-JSON bodies (no simple
// cross-site form posts) and malformed codes.

import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

export const AUTO_PAIR_PATH = '/_dev/auto-pair';
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
// The UI's normalized code (vaultPairing.ts normalizePairCode): ABCD-EFGH-JKLM-NP.
const CODE_RE = /^[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{2}$/;
const MAX_BODY = 4096;

function readEnvFile(file) {
  const out = {};
  for (const line of fs.readFileSync(file, 'utf8').split('\n')) {
    const i = line.indexOf('=');
    if (i > 0) out[line.slice(0, i)] = line.slice(i + 1);
  }
  return out;
}

/** The seed approver keys of a hub instance: the default user's, then each seeded account's. */
export function approverKeys(hubDir, env = readEnvFile(path.join(hubDir, 'instance.env'))) {
  const keys = [];
  if (env.APPROVER_KEY && fs.existsSync(env.APPROVER_KEY)) keys.push({ key: env.APPROVER_KEY, user: '' });
  const usersDir = path.join(hubDir, 'approver', 'users');
  if (fs.existsSync(usersDir)) {
    for (const user of fs.readdirSync(usersDir).sort()) {
      const key = path.join(usersDir, user, 'device.json');
      if (fs.existsSync(key)) keys.push({ key, user });
    }
  }
  return keys;
}

export function isLoopback(address = '') {
  return address === '::1' || address.startsWith('127.') || address.startsWith('::ffff:127.');
}

function runApprover(env, { key, user }, code) {
  const args = ['--import', './tests/helpers/vaultEndpointHarness.ts', 'scripts/local-runtime/approver.mjs', 'device',
    '--api', env.PROXY_URL, '--key', key, '--code', code, '--label', 'Local dev browser'];
  if (user) args.push('--user', user);
  return new Promise((resolve) => {
    const child = spawn(process.execPath, args, {
      cwd: ROOT,
      env: { ...process.env, HEIMDALL_LOCAL_UI_ORIGIN: env.UI_ORIGIN || '' },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let out = '';
    child.stdout.on('data', (b) => { out += b; });
    child.stderr.on('data', (b) => { out += b; });
    child.on('close', (status) => resolve({ ok: status === 0, out: out.trim() }));
  });
}

function reply(res, status, body) {
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(body));
}

/**
 * Returns a Connect-style handler `(req, res, next)`, or null when auto-pair is off.
 * `log` receives one line per attempt (never the code).
 */
export function createDevAutoPairHandler({ hubDir = process.env.HEIMDALL_LOCAL_AUTO_PAIR_HUB_DIR, log = console.log, approve = runApprover } = {}) {
  if (!hubDir) return null;
  const envFile = path.join(hubDir, 'instance.env');
  return (req, res, next) => {
    const url = (req.url || '').split('?')[0];
    if (!url.endsWith(AUTO_PAIR_PATH)) return next?.();
    if (req.method !== 'POST') return reply(res, 405, { error: 'POST only' });
    if (!isLoopback(req.socket?.remoteAddress)) return reply(res, 403, { error: 'loopback only' });
    if (!String(req.headers['content-type'] || '').startsWith('application/json')) return reply(res, 415, { error: 'application/json required' });
    let raw = '';
    req.on('data', (chunk) => {
      raw += chunk;
      if (raw.length > MAX_BODY) req.destroy();
    });
    req.on('end', async () => {
      let code = '';
      try { code = String(JSON.parse(raw)?.code || '').trim(); } catch { /* reported below */ }
      if (!CODE_RE.test(code)) return reply(res, 400, { error: 'malformed pairing code' });
      if (!fs.existsSync(envFile)) return reply(res, 503, { error: `no local hub instance at ${hubDir}` });
      const env = readEnvFile(envFile);
      const keys = approverKeys(hubDir, env);
      if (!keys.length) return reply(res, 503, { error: 'this local hub has no seed approver (started with --no-seed?)' });
      const failures = [];
      for (const k of keys) {
        const r = await approve(env, k, code);
        if (r.ok) {
          log(`[dev-auto-pair] browser paired with the seed approver${k.user ? ` of ${k.user}` : ''}`);
          return reply(res, 200, { ok: true });
        }
        failures.push(r.out.split('\n').pop());
      }
      log(`[dev-auto-pair] no seed approver could pair this browser: ${failures.join(' | ')}`);
      return reply(res, 422, { error: 'no seed approver could pair this browser', detail: failures });
    });
  };
}
