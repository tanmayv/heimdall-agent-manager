// Private Hub + bridge (+ browser UI) for the shared-browser end-to-end check.
// Everything lives under a fresh temp root with its own HOME and
// HEIMDALL_LOCAL_STATE_ROOT; inherited HEIMDALL_* variables are scrubbed first,
// so nothing reaches the caller's real Hub, bridges or bridge service.
import { execFile } from 'node:child_process';
import fs from 'node:fs/promises';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { promisify } from 'node:util';
import { scrubHeimdallEnv } from '../realHomeGuard.mjs';

const exec = promisify(execFile);

export async function freePorts(count) {
  const servers = await Promise.all(Array.from({ length: count }, () => new Promise((resolve, reject) => {
    const server = net.createServer();
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => resolve(server));
  })));
  const ports = servers.map(server => server.address().port);
  await Promise.all(servers.map(server => new Promise(resolve => server.close(resolve))));
  return ports;
}

export async function waitFor(predicate, label, ms = 20000, step = 100) {
  for (const deadline = Date.now() + ms; Date.now() < deadline;) {
    const result = await predicate();
    if (result) return result;
    await delay(step);
  }
  throw new Error('Timed out waiting for ' + label);
}

// binDir: source-built ham-hub, ham-bridge, ham-ctl, ham-dev-proxy, ham-pty-host.
// chromium: the shared browser's binary ([bridge] browser_binary).
// natsBin: nats-server for the Hub's private NATS (default: nats-server on PATH).
export async function startSharedBrowserStack({ binDir, chromium, natsBin = '', user = 'tanmay', log = console.log }) {
  scrubHeimdallEnv();
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'hsb-'));
  const local = path.join(root, 'local');
  const home = path.join(root, 'home');
  await fs.mkdir(home);
  const env = { ...process.env, HOME: home, XDG_CONFIG_HOME: path.join(home, '.config'),
    HEIMDALL_LOCAL_STATE_ROOT: local, ...(natsBin ? { HEIMDALL_E2E_NATS_BIN: natsBin } : {}) };
  const [hubPort, proxyPort, uiPort, oidcPort, bridgePort, endpointPort] = await freePorts(6);
  const launch = (kind, verb, args = []) => exec('bash', ['scripts/local-' + kind + '.sh', verb, '--name', 'sb', ...args],
    { env, timeout: 240000, maxBuffer: 16 << 20 });
  const stack = {
    root, local, env, user, uiOrigin: 'http://127.0.0.1:' + uiPort, proxyUrl: 'http://127.0.0.1:' + proxyPort,
    bridgeLog: path.join(local, 'bridges/sb/logs/bridge.log'),
    async api(route, method = 'GET', body) {
      const response = await fetch(stack.proxyUrl + '/api/v1' + route, {
        method, body: body && JSON.stringify(body), signal: AbortSignal.timeout(35000),
        headers: { 'X-Dev-User': user, 'Content-Type': 'application/json', Origin: stack.uiOrigin },
      });
      const result = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(method + ' ' + route + ': ' + response.status + ' ' + JSON.stringify(result.error || result));
      return result.data;
    },
    // Read-only queries against the private Hub database.
    async sql(query, args = []) {
      const db = path.join(local, 'hubs/sb/hub.db');
      const { stdout } = await exec('python3', ['-c', 'import sqlite3,json,sys; c=sqlite3.connect("file:"+sys.argv[1]+"?mode=ro",uri=True); '
        + 'print(json.dumps(c.execute(sys.argv[2],json.loads(sys.argv[3])).fetchall()))', db, query, JSON.stringify(args)]);
      return JSON.parse(stdout);
    },
    // A browser asking to join the vault shows a pairing code; the hub's seed
    // approver approves it headlessly (local-hub.sh approve-device).
    async approveDevice(code) {
      await launch('hub', 'approve-device', ['--code', code.replace(/\s/g, '')]);
    },
    async stop() {
      for (const kind of ['bridge', 'hub']) {
        try { await launch(kind, 'stop'); } catch (error) { log('stop ' + kind + ': ' + error.message.split('\n')[0]); }
      }
      // The shared browser outlives its bridge (docs/shared-browser.md); stop only
      // the processes whose profile lives under this run's temp root.
      for (const pid of await fs.readdir('/proc').catch(() => [])) {
        if (!/^\d+$/.test(pid)) continue;
        const cmdline = await fs.readFile('/proc/' + pid + '/cmdline', 'utf8').catch(() => '');
        if (cmdline.includes('--user-data-dir=' + root + '/')) {
          try { process.kill(Number(pid), 'SIGTERM'); } catch { /* already gone */ }
        }
      }
      await delay(500);
      await fs.rm(root, { recursive: true, force: true });
    },
  };
  try {
    await launch('hub', 'start', ['--hub-port', String(hubPort), '--proxy-port', String(proxyPort),
      '--ui-port', String(uiPort), '--oidc-port', String(oidcPort), '--user', user,
      '--no-plan-limits', '--build', 'none', '--bin-dir', binDir]);
    log('hub ready at ' + stack.uiOrigin);
    await launch('bridge', 'start', ['--hub', 'sb', '--port', String(bridgePort), '--local-endpoint-port', String(endpointPort),
      '--build', 'none', '--bin-dir', binDir, '--pty-host-bin', path.join(binDir, 'ham-pty-host'),
      '--browser-binary', chromium, '--auto-enroll']);
    const config = await fs.readFile(path.join(local, 'bridges/sb/config.toml'), 'utf8');
    if (!config.includes('browser_binary = ' + JSON.stringify(chromium))) throw new Error('bridge config lacks browser_binary');
    const bridge = await waitFor(async () => (await stack.api('/browser/bridges')).find(b => b.online && b.supported),
      'an online bridge advertising browser sessions', 60000, 500);
    stack.bridgeId = bridge.bridge_id;
    stack.agentPort = await waitFor(async () => {
      const text = await fs.readFile(stack.bridgeLog, 'utf8').catch(() => '');
      const match = [...text.matchAll(/CDP proxy listening on 127\.0\.0\.1:(\d+)/g)].pop();
      return match ? Number(match[1]) : 0;
    }, 'the bridge CDP proxy', 30000, 250);
    log('bridge ' + stack.bridgeId + ' online; agent CDP proxy on ' + stack.agentPort);
    return stack;
  } catch (error) {
    await stack.stop();
    throw error;
  }
}
