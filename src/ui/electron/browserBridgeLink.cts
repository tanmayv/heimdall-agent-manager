// The desktop app's link to bridges on this machine for desktop webview
// browser tabs (docs/shared-browser.md, "Desktop-backed sessions").
//
// A running bridge writes <state_dir>/desktop-browser.json (owner-only):
// {v, endpoint, token, pid, bridge_id}. The app finds those files for the
// profiles `ham-bridge list --json` reports (plus any listed in
// HEIMDALL_DESKTOP_BROWSER_CONTROL, for development bridges that are not
// installed profiles) and speaks the bridge's local JSONL protocol with that
// token: desktop.browser.register|unregister|bind|input. A bridge is "local"
// exactly when such a file names it and its process is alive; everything else
// keeps the streamed browser.
//
// The control token never leaves the main process; the renderer only learns
// which bridge ids are local and whether a call worked.

const fs = require('fs');
const net = require('net');
const path = require('path');
const crypto = require('crypto');

const DESKTOP_CONTROL_FILE = 'desktop-browser.json';
const CONTROL_ENV = 'HEIMDALL_DESKTOP_BROWSER_CONTROL';
const CALL_TIMEOUT_MS = 5000;
const MAX_REPLY_BYTES = 64 * 1024;
const MAX_CONTROL_BYTES = 16 * 1024;
// `ham-bridge list` runs a process; its answer is reused this long.
const PROFILE_CACHE_MS = 15_000;
const BRIDGE_ID_PATTERN = /^[A-Za-z0-9_.:-]{1,128}$/;
const TOKEN_PATTERN = /^[A-Za-z0-9_-]{16,256}$/;
const LOOPBACK_HOSTS = new Set(['127.0.0.1', '::1', '[::1]', 'localhost']);

interface DesktopControl {
  bridgeId: string;
  endpoint: string;
  token: string;
  pid: number;
  file: string;
}

type EndpointAddress = { path: string } | { host: string; port: number };

function validBridgeId(value: unknown): value is string {
  return typeof value === 'string' && BRIDGE_ID_PATTERN.test(value);
}

// unix:<path> or tcp:<loopback host>:<port>; anything else is refused, so a
// tampered file cannot point the app (and its token) at another machine.
// unix: is refused on Windows: Node's net dials a {path} there as a named pipe,
// never a Winsock AF_UNIX socket (EACCES), so Windows bridges publish tcp.
function endpointAddress(endpoint: unknown, platform: string = process.platform): EndpointAddress | null {
  const text = typeof endpoint === 'string' ? endpoint : '';
  if (text.startsWith('unix:')) {
    if (platform === 'win32') return null;
    const socketPath = text.slice(5);
    return socketPath && path.isAbsolute(socketPath) ? { path: socketPath } : null;
  }
  if (text.startsWith('tcp:')) {
    const rest = text.slice(4);
    const colon = rest.lastIndexOf(':');
    if (colon <= 0) return null;
    const host = rest.slice(0, colon);
    const digits = rest.slice(colon + 1);
    if (!/^\d{1,5}$/.test(digits) || !LOOPBACK_HOSTS.has(host)) return null;
    const port = Number(digits);
    if (port < 1 || port > 65535) return null;
    return { host: host === 'localhost' ? '127.0.0.1' : host.replace(/^\[|\]$/g, ''), port };
  }
  return null;
}

function parseControl(raw: string, file: string, platform: string = process.platform): DesktopControl | null {
  let value: any;
  try { value = JSON.parse(raw); } catch { return null; }
  if (!value || typeof value !== 'object' || value.v !== 1) return null;
  if (!validBridgeId(value.bridge_id) || typeof value.token !== 'string' || !TOKEN_PATTERN.test(value.token)) return null;
  if (!endpointAddress(value.endpoint, platform)) return null;
  const pid = Number(value.pid);
  if (!Number.isSafeInteger(pid) || pid <= 0) return null;
  return { bridgeId: value.bridge_id, endpoint: value.endpoint, token: value.token, pid, file };
}

function processAlive(pid: number): boolean {
  try { process.kill(pid, 0); return true; } catch (error: any) { return error?.code === 'EPERM'; }
}

// The control file must be a regular file of this OS user that no one else
// can read or write (the bridge writes it 0600). Not checked on Windows,
// where the bridge state dir is already per-user.
function controlFileTrusted(stat: any, platform: string = process.platform, uid = typeof process.getuid === 'function' ? process.getuid() : -1): boolean {
  if (!stat?.isFile?.()) return false;
  if (platform === 'win32') return true;
  return (stat.mode & 0o077) === 0 && (uid < 0 || stat.uid === uid);
}

// One JSONL request on the bridge's local endpoint; resolves with the parsed
// reply ({ok, data} or {ok:false, error:{code,message}}), never rejects.
function callEndpoint(control: DesktopControl, method: string, params: Record<string, unknown>,
  { connect = net.createConnection, timeoutMs = CALL_TIMEOUT_MS, platform = process.platform }: { connect?: any; timeoutMs?: number; platform?: string } = {}): Promise<any> {
  const address = endpointAddress(control.endpoint, platform);
  if (!address) return Promise.resolve({ ok: false, error: { code: 'invalid', message: 'bridge endpoint is not local or not usable on this OS' } });
  const id = `desk_${crypto.randomBytes(6).toString('hex')}`;
  const line = `${JSON.stringify({ v: 1, id, token: control.token, method, params })}\n`;
  return new Promise((resolve) => {
    let settled = false;
    let buffer = '';
    const socket = connect(address);
    const finish = (reply: any) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { socket.destroy(); } catch { /* closed */ }
      resolve(reply);
    };
    const timer = setTimeout(() => finish({ ok: false, error: { code: 'timeout', message: 'the bridge did not answer' } }), timeoutMs);
    socket.setEncoding?.('utf8');
    socket.on('connect', () => socket.write(line));
    socket.on('data', (chunk: string) => {
      buffer += chunk;
      if (buffer.length > MAX_REPLY_BYTES) return finish({ ok: false, error: { code: 'invalid', message: 'bridge reply too large' } });
      const newline = buffer.indexOf('\n');
      if (newline < 0) return;
      let reply: any;
      try { reply = JSON.parse(buffer.slice(0, newline)); } catch { reply = null; }
      if (!reply || typeof reply !== 'object' || reply.id !== id) return finish({ ok: false, error: { code: 'invalid', message: 'unexpected bridge reply' } });
      finish(reply);
    });
    socket.on('error', (error: any) => finish({ ok: false, error: { code: 'unavailable', message: String(error?.message || error) } }));
    socket.on('close', () => finish({ ok: false, error: { code: 'unavailable', message: 'the bridge closed the connection' } }));
  });
}

interface BridgeLinkDeps {
  // State dirs of the bridge profiles installed for this OS user.
  stateDirs: () => Promise<string[]>;
  // The views' relay endpoint (http://127.0.0.1:<port>/<token>/).
  relayEndpoint: () => Promise<string>;
  extraControlFiles?: string[];
  readFile?: (file: string) => string;
  statFile?: (file: string) => any;
  alive?: (pid: number) => boolean;
  call?: (control: DesktopControl, method: string, params: Record<string, unknown>) => Promise<any>;
  now?: () => number;
  log?: (message: string) => void;
  platform?: string;
}

// The control token never leaves the main process: not in a log line, nor in
// an error returned to the renderer.
function redactToken(message: string, token: string): string {
  return token ? message.split(token).join('<token>') : message;
}

// A reply's error for the main-process log: code and message, never the token.
function describeFailure(reply: any, token: string): string {
  const code = String(reply?.error?.code || 'unavailable');
  const message = redactToken(String(reply?.error?.message || 'no reply'), token);
  return `${code}: ${message.slice(0, 300)}`;
}

function createBridgeLink(deps: BridgeLinkDeps) {
  const log = deps.log || ((message: string) => console.warn(`[heimdall] ${message}`));
  const readFile = deps.readFile || ((file: string) => {
    const fd = fs.openSync(file, 'r');
    try {
      const buffer = Buffer.alloc(MAX_CONTROL_BYTES);
      const size = fs.readSync(fd, buffer, 0, buffer.length, 0);
      return buffer.subarray(0, size).toString('utf8');
    } finally { fs.closeSync(fd); }
  });
  const statFile = deps.statFile || ((file: string) => fs.statSync(file));
  const alive = deps.alive || processAlive;
  const platform = deps.platform || process.platform;
  const call = deps.call || ((control: DesktopControl, method: string, params: Record<string, unknown>) => callEndpoint(control, method, params, { platform }));
  const now = deps.now || Date.now;
  let dirs: { at: number; value: Promise<string[]> } | null = null;
  // Control files already reported as unusable, so the log is not repeated on every poll.
  const reportedUnusable = new Set<string>();
  // bridge id -> the control token and relay it was registered with.
  const registered = new Map<string, { token: string; relay: string; pid: number; endpoint: string }>();

  function stateDirs(): Promise<string[]> {
    if (!dirs || now() - dirs.at > PROFILE_CACHE_MS) {
      const value = deps.stateDirs().catch((error: any) => { log(`bridge profiles unavailable: ${error?.message || error}`); return []; });
      dirs = { at: now(), value };
    }
    return dirs.value;
  }

  async function controls(): Promise<DesktopControl[]> {
    const files = [
      ...(await stateDirs()).filter((dir) => typeof dir === 'string' && dir).map((dir) => path.join(dir, DESKTOP_CONTROL_FILE)),
      ...(deps.extraControlFiles || []),
    ];
    const found: DesktopControl[] = [];
    for (const file of [...new Set(files)]) {
      try {
        if (!controlFileTrusted(statFile(file), platform)) continue;
        const raw = readFile(file);
        const control = parseControl(raw, file, platform);
        if (!control) {
          // An older Windows bridge publishes unix:, which this OS cannot dial:
          // say why that bridge keeps the streamed browser.
          if (platform === 'win32' && !reportedUnusable.has(file) && /"endpoint"\s*:\s*"unix:/.test(raw)) {
            reportedUnusable.add(file);
            log(`${file}: the bridge's unix: endpoint cannot be dialed on Windows; update the bridge so it publishes tcp loopback (its browser tabs stay streamed)`);
          }
          continue;
        }
        if (alive(control.pid)) found.push(control);
      } catch { /* no bridge running there */ }
    }
    return found;
  }

  async function find(bridgeId: string): Promise<DesktopControl | null> {
    return (await controls()).find((control) => control.bridgeId === bridgeId) || null;
  }

  async function localBridges(): Promise<string[]> {
    return [...new Set((await controls()).map((control) => control.bridgeId))];
  }

  const failure = (reply: any, fallback: string, token = '') => ({
    ok: false, code: String(reply?.error?.code || 'unavailable'), error: redactToken(String(reply?.error?.message || fallback), token),
  });

  // Registers the relay with the bridge. Called before every desktop open: a
  // repeat is a no-op on the bridge, and it re-registers after the bridge
  // dropped the relay (or restarted with a new token).
  async function connect(bridgeId: unknown): Promise<any> {
    if (!validBridgeId(bridgeId)) return { ok: false, code: 'invalid', error: 'Invalid bridge id.' };
    const control = await find(bridgeId);
    if (!control) {
      registered.delete(bridgeId);
      return { ok: false, code: 'not_local', error: 'That bridge is not running on this computer.' };
    }
    let relay = '';
    let reply: any;
    try {
      relay = await deps.relayEndpoint();
      reply = await call(control, 'desktop.browser.register', { relay });
    } catch (error: any) {
      reply = { ok: false, error: { code: 'unavailable', message: String(error?.message || error) } };
    }
    if (!reply?.ok) {
      registered.delete(bridgeId);
      log(`bridge ${bridgeId}: relay registration failed at ${control.endpoint} (${describeFailure(reply, control.token)}); its browser tabs stay streamed`);
      return failure(reply, 'The bridge refused the desktop browser.', control.token);
    }
    registered.set(bridgeId, { token: control.token, relay, pid: control.pid, endpoint: control.endpoint });
    return { ok: true, control };
  }

  async function bind(bridgeId: unknown, sessionId: string, targetId: string): Promise<any> {
    const control = validBridgeId(bridgeId) ? await find(bridgeId) : null;
    if (!control) return { ok: false, code: 'not_local', error: 'That bridge is not running on this computer.' };
    const reply = await call(control, 'desktop.browser.bind', { session_id: sessionId, target_id: targetId });
    return reply?.ok ? { ok: true } : failure(reply, 'The bridge could not attach the browser tab.', control.token);
  }

  // A person's native input in a session's view: a take on the bridge.
  async function input(bridgeId: string, sessionId: string, viewer: string): Promise<any> {
    const control = validBridgeId(bridgeId) ? await find(bridgeId) : null;
    if (!control) return { ok: false, code: 'not_local', error: 'That bridge is not running on this computer.' };
    const params: Record<string, unknown> = { session_id: sessionId };
    if (viewer) params.viewer = viewer;
    const reply = await call(control, 'desktop.browser.input', params);
    if (!reply?.ok) log(`bridge ${bridgeId}: native input not reported (${reply?.error?.code || 'unavailable'})`);
    return reply?.ok ? { ok: true } : failure(reply, 'The bridge did not take the input.', control.token);
  }

  // The app is closing: each bridge ends this relay's sessions now instead of
  // when it notices the relay is gone.
  async function dispose(): Promise<void> {
    const entries = [...registered.entries()];
    registered.clear();
    await Promise.all(entries.map(async ([bridgeId, known]) => {
      const reply = await call({ bridgeId, endpoint: known.endpoint, token: known.token, pid: known.pid, file: '' }, 'desktop.browser.unregister', {});
      if (!reply?.ok) log(`bridge ${bridgeId}: unregister failed (${reply?.error?.code || 'unavailable'})`);
    }));
  }

  return { localBridges, connect, bind, input, dispose, registered };
}

// HEIMDALL_DESKTOP_BROWSER_CONTROL: extra control files (path-list separated),
// for development bridges that are not installed profiles.
function extraControlFiles(env: Record<string, string | undefined> = process.env): string[] {
  return String(env[CONTROL_ENV] || '').split(path.delimiter).map((file) => file.trim()).filter((file) => file && path.isAbsolute(file));
}

module.exports = {
  createBridgeLink, callEndpoint, parseControl, endpointAddress, controlFileTrusted, extraControlFiles,
  DESKTOP_CONTROL_FILE, CONTROL_ENV,
};
