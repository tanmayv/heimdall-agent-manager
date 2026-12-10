// Test helper (node): run tools/mock-oidc and sign in to a local hub like a
// browser. The hub accepts only OIDC: a browser session cookie from the real
// authorization-code flow, or an OIDC bearer (device-proof gated on most routes).
//
//   const mock = await startMockOidc();
//   spawn(hubBin, [...args, '--ui-origin', base], { env: { ...process.env, ...mock.hubEnv(base) } })
//   const cookie = await hubLogin(base, 'alice');
//   fetch(url, { headers: sessionHeaders(cookie, base) })   // Origin satisfies CSRF
import { spawn } from 'node:child_process';
import net from 'node:net';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const MOCK = path.join(REPO_ROOT, 'tools', 'mock-oidc', 'mock_oidc.py');
export const SESSION_COOKIE = '__Host-heimdall_session';
export const LOGIN_COOKIE = '__Host-heimdall_login';

export function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.unref();
    s.on('error', reject);
    s.listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => resolve(port)); });
  });
}

// A cold Python start on a CI runner (Windows especially) can take well over
// 10 s, so wait generously; a provider that exits fails at once with its stderr.
const MOCK_START_TIMEOUT_MS = 30_000;
const MOCK_START_ATTEMPTS = 3;

// One start attempt on a fresh port. Resolves with the running child, or
// rejects with why it did not come up (its stderr tail when it exited).
async function spawnMockOidc(username, clientId) {
  const port = await freePort();
  const child = spawn(process.env.PYTHON || 'python3', [MOCK, '--port', String(port), '--username', username, '--client-id', clientId], { stdio: ['ignore', 'ignore', 'pipe'] });
  let stderr = '';
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (chunk) => { stderr = (stderr + chunk).slice(-4096); });
  let exited = '';
  child.on('error', (err) => { exited ||= `spawn failed: ${err.message}`; });
  child.on('exit', (code, signal) => { exited ||= `exited (${signal || code})`; });
  const issuer = `http://127.0.0.1:${port}/application/o/heimdall-native/`;
  const started = Date.now();
  for (;;) {
    try { if ((await fetch(`${issuer}jwks/`)).ok) return { child, port, issuer }; } catch { /* not up yet */ }
    if (exited) throw new Error(`mock OIDC provider ${exited} on port ${port}${stderr.trim() ? `:\n${stderr.trim()}` : ''}`);
    if (Date.now() - started > MOCK_START_TIMEOUT_MS) {
      child.kill();
      throw new Error(`mock OIDC provider did not start within ${MOCK_START_TIMEOUT_MS / 1000}s on port ${port}${stderr.trim() ? `:\n${stderr.trim()}` : ''}`);
    }
    await new Promise((r) => setTimeout(r, 50));
  }
}

export async function startMockOidc({ username = 'dev', clientId = 'heimdall-web' } = {}) {
  // Retry an early exit: freePort() releases its port before Python binds it,
  // so another process can take it in between.
  let child, port, issuer;
  for (let attempt = 1; ; attempt += 1) {
    try {
      ({ child, port, issuer } = await spawnMockOidc(username, clientId));
      break;
    } catch (err) {
      if (attempt >= MOCK_START_ATTEMPTS || /did not start within/.test(err.message)) throw err;
      console.error(`${err.message}\nretrying (${attempt + 1}/${MOCK_START_ATTEMPTS})`);
    }
  }
  return {
    port,
    issuer,
    stop: () => child.kill(),
    // Hub environment for this provider. `hubBase` sets the redirect URI so the
    // callback lands on this hub even when --ui-origin names another origin.
    hubEnv(hubBase) {
      return {
        HAM_OIDC_ALLOW_INSECURE_LOCALHOST: '1',
        HAM_OIDC_ISSUER: issuer,
        HAM_OIDC_JWKS_URL: `${issuer}jwks/`,
        HAM_OIDC_USERINFO_URL: `${issuer}userinfo/`,
        HAM_OIDC_AUTHORIZE_URL: `${issuer}authorize/`,
        HAM_OIDC_TOKEN_URL: `${issuer}token/`,
        HAM_OIDC_END_SESSION_URL: `${issuer}end-session/`,
        HAM_OIDC_API_AUDIENCE: 'heimdall-api',
        HAM_OIDC_API_SCOPE: 'heimdall.api',
        HAM_OIDC_WEB_CLIENT_ID: clientId,
        HAM_AUTO_PROVISION_USERS: 'true',
        HAM_OIDC_CLAIM_EXISTING_USERS: 'true',
        ...(hubBase ? { HAM_OIDC_REDIRECT_URI: `${hubBase.replace(/\/$/, '')}/api/v1/auth/callback` } : {}),
      };
    },
    async accessToken(user = username) {
      const res = await fetch(`http://127.0.0.1:${port}/__mock/access-token`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ username: user }) });
      return (await res.json()).access_token;
    },
  };
}

function setCookie(res, name) {
  for (const value of res.headers.getSetCookie()) {
    const pair = value.split(';', 1)[0];
    const eq = pair.indexOf('=');
    if (pair.slice(0, eq).trim() === name && pair.slice(eq + 1)) return pair.slice(eq + 1);
  }
  return '';
}

// hubLogin runs /api/v1/auth/login -> mock authorize -> /api/v1/auth/callback and
// returns the raw __Host-heimdall_session value. An empty username adds no
// login_hint (through ham-dev-proxy that signs in as the proxy's selected user).
export async function hubLogin(base, username = 'dev', returnTo = '/') {
  base = base.replace(/\/$/, '');
  const start = await fetch(`${base}/api/v1/auth/login?return_to=${encodeURIComponent(returnTo)}`, { redirect: 'manual' });
  if (start.status !== 302) throw new Error(`/api/v1/auth/login returned ${start.status}`);
  const loginState = setCookie(start, LOGIN_COOKIE);
  const hint = username ? `&login_hint=${encodeURIComponent(username)}` : '';
  const authz = await fetch(`${start.headers.get('location')}${hint}`, { redirect: 'manual' });
  if (authz.status !== 302) throw new Error(`mock authorize returned ${authz.status}`);
  // Deliver the callback to `base` whatever origin the redirect URI names (e.g. a
  // UI dev server that is not running yet); the session cookie is host-scoped.
  const cb = new URL(authz.headers.get('location'), base);
  const callback = `${base}${cb.pathname}${cb.search}`;
  const done = await fetch(callback, { redirect: 'manual', headers: { Cookie: `${LOGIN_COOKIE}=${loginState}` } });
  const session = setCookie(done, SESSION_COOKIE);
  if (done.status !== 302 || !session) throw new Error(`callback failed: ${done.status} ${done.headers.get('location')} ${await done.text()}`);
  return session;
}

export function sessionHeaders(session, uiOrigin, extra = {}) {
  return { Cookie: `${SESSION_COOKIE}=${session}`, Origin: uiOrigin.replace(/\/$/, ''), ...extra };
}

// sessionPool lazily signs each username in once.
export function sessionPool(base) {
  const sessions = new Map();
  return async (username) => {
    if (!sessions.has(username)) sessions.set(username, await hubLogin(base, username));
    return sessions.get(username);
  };
}
