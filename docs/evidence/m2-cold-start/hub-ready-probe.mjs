// M2: start the container (local-run-m2.sh start, cloud limits) and poll the hub's own
// view of the bridge every 50 ms until it reports it connected and unlocked.
import { spawn, execFileSync } from 'node:child_process';
import { hubLogin, sessionHeaders } from '../../../tests/e2e/hubOidc.mjs';
const api = 'http://127.0.0.1:18380';
const s = await hubLogin(api, '');
const h = sessionHeaders(s, 'http://127.0.0.1:15173');
const view = async () => { const r = await fetch(`${api}/api/v1/bridges`, { headers: h }); const j = await r.json(); return j.data.find((b) => b.kind === 'remote'); };
const env = { ...process.env, M2_LIMITS: '--cpus 0.5 --memory 4g', C35_IMAGE: process.env.C35_IMAGE || 'localhost/heimdall-remote-bridge:m2' };
execFileSync('bash', [new URL('./local-run-m2.sh', import.meta.url).pathname, 'stop'], { env, stdio: 'ignore' });
for (let i = 0; i < 100; i++) { const b = await view(); if (!b.runtime_connected) break; await new Promise((r) => setTimeout(r, 100)); }
const before = await view();
const t0 = Date.now();
const child = spawn('bash', [new URL('./local-run-m2.sh', import.meta.url).pathname, 'start'], { env, stdio: ['ignore', 'pipe', 'ignore'] });
let marks = {}; let last = '';
while (Date.now() - t0 < 60000) {
  const b = await view();
  const key = `${b.status}/${b.remote_state}/${b.runtime_connected}/${b.vault_status ?? b.vault ?? ''}`;
  if (key !== last) { marks[key] = Date.now() - t0; last = key; }
  if (b.runtime_connected && b.remote_state === 'connected' && /unlock/.test(JSON.stringify(b))) break;
  await new Promise((r) => setTimeout(r, 50));
}
let hello = ''; child.stdout.on('data', (d) => { hello += d; }); await new Promise((r) => child.on('close', r));
console.log(JSON.stringify({ before: `${before.status}/${before.remote_state}/${before.runtime_connected}`, transitions_ms: marks, local_run_hello_ms: hello.trim().split('\n').pop() }));
