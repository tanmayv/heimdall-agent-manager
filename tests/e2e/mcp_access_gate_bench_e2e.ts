// P2d measurement (chain "Ninjy MCP usage issues"): app-lock wait and latency of
// device reads through the real /api/v1/mcp endpoint, 5 calls in parallel, on an
// isolated native Hub + Bridge. Synthetic account and vault only.
//
//   HEIMDALL_E2E_HUB_BIN=... HEIMDALL_E2E_BRIDGE_BIN=... HEIMDALL_E2E_CTL_BIN=... \
//   HEIMDALL_E2E_NATS_BIN=... [P2D_EXTRA_BRIDGES=40] [P2D_ROUNDS=10] \
//   node --import ./tests/helpers/vaultEndpointHarness.ts tests/e2e/mcp_access_gate_bench_e2e.ts
//
// The owner's directory is grown first by enrolling P2D_EXTRA_BRIDGES extra
// bridges (one signed approval entry and one device row each), so directory
// verification costs what it does for a real owner. Only one bridge runs.
// The hub logs every request of 1 ms or more (HEIMDALL_DB_SLOW_MS=1) with its
// app_lock_wait_ns; the script reads those lines for /api/v1/mcp and prints one
// SUMMARY JSON line. Build ham-bridge with HAM_KEYSTORE_FILE=1.
import fs from 'node:fs';
import path from 'node:path';
import { spawn, type ChildProcess } from 'node:child_process';
import { nativeMcpHub, eventually, pause } from '../helpers/nativeMcpAcceptance.ts';
import { freePort } from './hubOidc.mjs';

const scope = 'mcp:chains mcp:tasks:read mcp:agents:read mcp:instances:read mcp:memories:read mcp:projects:read mcp:issues:read mcp:artifacts:read';
const EXTRA = Number(process.env.P2D_EXTRA_BRIDGES ?? '40');
const ROUNDS = Number(process.env.P2D_ROUNDS ?? '10');
const reads: [string, unknown][] = [['artifacts.list', {}], ['memories.list', {}], ['issues.list', {}], ['projects.list', {}], ['chains.list', {}]];

const stats = (xs: number[]) => {
  const s = [...xs].sort((a, b) => a - b);
  const at = (q: number) => s.length ? s[Math.min(s.length - 1, Math.floor(q * s.length))] : 0;
  return { n: s.length, median: at(0.5), p95: at(0.95), max: s.length ? s[s.length - 1] : 0, sum: s.reduce((a, b) => a + b, 0) };
};
const ms = (ns: number) => Math.round(ns / 1e4) / 100;

async function main() {
  const h = await nativeMcpHub({ hubEnv: { HEIMDALL_DB_SLOW_MS: '1', HEIMDALL_DB_SAMPLE_N: '0' } });
  const bin = process.env.HEIMDALL_E2E_BRIDGE_BIN!;
  const hubLog = path.join(h.root, 'hub.log');
  const children: ChildProcess[] = [];
  const enroll = async (name: string) => {
    const dir = path.join(h.root, 'bridge-' + name); fs.mkdirSync(dir);
    const home = path.join(dir, 'home'); fs.mkdirSync(home);
    const env: NodeJS.ProcessEnv = { ...process.env, HOME: home, USERPROFILE: home, XDG_CONFIG_HOME: path.join(home, '.config'), PATH: path.join(h.root, 'bin') + path.delimiter + (process.env.PATH || '') };
    for (const key of Object.keys(env)) if (key.startsWith('HEIMDALL_') && !key.startsWith('HEIMDALL_E2E_')) delete env[key];
    Object.assign(env, { HAM_TLS_CA_FILE: h.certFile, HEIMDALL_KEYSTORE_DIR: path.join(dir, 'keystore') });
    const args = ['--config', path.join(dir, 'config.toml'), '--bridge-token-file', path.join(dir, 'bridge.token'), '--port', String(await freePort()), '--data-dir', path.join(dir, 'data'), '--local-endpoint-port', String(await freePort()), '--local-run-dir', path.join(dir, 'run')];
    let output = '';
    const enrolling = spawn(bin, ['enroll', '--hub', h.base, '--headless', ...args], { cwd: dir, env, stdio: ['ignore', 'pipe', 'pipe'] });
    enrolling.stdout!.on('data', b => output += b); enrolling.stderr!.on('data', b => output += b);
    const code = await eventually(async () => /^\s+([A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{2})\s*$/m.exec(output)?.[1], `bridge ${name} pairing code`);
    const id = await h.approveBridge(code);
    await eventually(async () => enrolling.exitCode !== null ? (enrolling.exitCode === 0 ? true : Promise.reject(new Error('enroll failed: ' + output))) : undefined, `bridge ${name} enrollment exit`);
    const log = path.join(h.root, `bridge-${name}.log`);
    return {
      id,
      start() { const fd = fs.openSync(log, 'a', 0o600); const child = spawn(bin, args, { cwd: dir, env: { ...env, HEIMDALL_HAM_CTL_BIN: process.env.HEIMDALL_E2E_CTL_BIN }, stdio: ['ignore', fd, fd] }); fs.closeSync(fd); children.push(child); },
    };
  };
  const status = async (id: string) => { const r = await h.request('GET', '/api/v1/bridges'); const rows = r.data?.bridges ?? r.data; return rows.find((b: any) => b.bridge_id === id); };
  try {
    const t0 = Date.now();
    for (let i = 0; i < EXTRA; i++) await enroll('extra' + i);
    const L = await enroll('local');
    const directory = (await h.request('GET', '/api/v1/vault/directory')).data;
    console.log(`DIRECTORY log=${directory?.log?.length} devices=${directory?.devices?.length} grown_in_ms=${Date.now() - t0}`);
    L.start();
    await eventually(async () => (await status(L.id))?.status === 'online' ? true : undefined, 'bridge online', 60000);
    const device = await h.grant(scope, 'device');
    const call = async (name: string, args: unknown) => {
      const s = Date.now();
      const r = await h.rpc(device, 'tools/call', { name, arguments: args });
      return { ok: !(r.json.result?.isError || r.json.error), ms: Date.now() - s, text: String(r.json.result?.content?.[0]?.text ?? r.json.error?.message ?? '').slice(0, 200) };
    };
    for (const [name, args] of reads) { const r = await call(name, args); if (!r.ok) throw new Error(`warm-up ${name}: ${r.text}`); }
    await pause(1500);
    const mark = fs.statSync(hubLog).size;
    const client: number[] = []; const burst: number[] = []; let failures = 0;
    for (let round = 0; round < ROUNDS; round++) {
      const s = Date.now();
      const rs = await Promise.all(reads.map(([name, args]) => call(name, args)));
      burst.push(Date.now() - s);
      for (const r of rs) { client.push(r.ms); if (!r.ok) { failures++; console.log('ERROR ' + r.text); } }
      // Slow-request lines share a 10 lines/s bucket: keep rounds apart.
      await pause(1500);
    }
    const lines = fs.readFileSync(hubLog).subarray(mark).toString('utf8').split('\n').filter(l => l.includes('db_slow_request') && l.includes('route="/api/v1/mcp"'));
    const field = (l: string, k: string) => Number(new RegExp(`\\b${k}=(\\d+)`).exec(l)?.[1] ?? 'NaN');
    const wait = lines.map(l => field(l, 'app_lock_wait_ns')).filter(Number.isFinite);
    const req = lines.map(l => field(l, 'request_ns')).filter(Number.isFinite);
    const hold = lines.map(l => field(l, 'tx_hold_ns')).filter(Number.isFinite);
    const dropped = lines.map(l => field(l, 'dropped_since_last')).filter(Number.isFinite).reduce((a, b) => a + b, 0);
    const holders = lines.map(l => /lock_holder=(\S+)/.exec(l)?.[1]?.replace(/\/held_ns=.*$/, '')).filter(Boolean);
    const holderCounts = holders.reduce((m: Record<string, number>, k) => (m[k!] = (m[k!] ?? 0) + 1, m), {});
    const w = stats(wait), r = stats(req), t = stats(hold), c = stats(client), b = stats(burst);
    const summary = {
      hub: process.env.HEIMDALL_E2E_HUB_BIN, directory_log: directory?.log?.length, directory_devices: directory?.devices?.length, rounds: ROUNDS, calls: client.length, failures,
      mcp_lines: lines.length, dropped_lines: dropped,
      app_lock_wait_ms: { median: ms(w.median), p95: ms(w.p95), max: ms(w.max), sum: ms(w.sum) },
      hub_request_ms: { median: ms(r.median), p95: ms(r.p95), max: ms(r.max) },
      uow_hold_ms: { median: ms(t.median), p95: ms(t.p95), max: ms(t.max), sum: ms(t.sum) },
      client_call_ms: { median: c.median, p95: c.p95, max: c.max },
      burst_of_5_ms: { median: b.median, p95: b.p95, max: b.max },
      lock_holders: holderCounts,
    };
    fs.writeFileSync(path.join(h.root, 'p2d-lines.log'), lines.join('\n'), { mode: 0o600 });
    console.log('SUMMARY ' + JSON.stringify(summary));
  } finally {
    console.log('ROOT ' + h.root);
    for (const c of children) if (c.exitCode === null) { c.kill('SIGTERM'); for (let i = 0; i < 100 && c.exitCode === null; i++) await pause(100); if (c.exitCode === null) c.kill('SIGKILL'); }
    await h.close();
  }
}

main().catch(error => { console.error('FAIL ' + (error.stack || error.message)); process.exit(1); });
