// REQ-NMU-8 live repeat (chain "Ninjy MCP usage issues"): the U1/U2/U3 scenarios
// through the real /api/v1/mcp endpoint of an isolated native Hub + Bridge.
// Synthetic account and vault only; nothing here talks to a live bridge or hub.
//
//   HEIMDALL_E2E_HUB_BIN=... HEIMDALL_E2E_BRIDGE_BIN=... HEIMDALL_E2E_CTL_BIN=... \
//   HEIMDALL_E2E_NATS_BIN=... node --import ./tests/helpers/vaultEndpointHarness.ts \
//     tests/e2e/nmu_live_repeat_e2e.ts
//
// Build ham-bridge with HAM_KEYSTORE_FILE=1 (scripts/unix/build-binaries.sh) so the
// bridges keep their keys in 0600 files under the private root, not the Keychain.
//
// SIMULATED CLOUD BRIDGE. A real cloud bridge is a container that a Cloudflare
// Worker starts. Here a second native ham-bridge ("R") plays it: it is enrolled
// normally, then marked kind=remote with a sleeping remote_bridges row by SQL on
// the private hub.db (the same rows src/hub/app/mcp_remote_pending_test.odin
// inserts), and a loopback fake Worker (the hub's real worker_client routes:
// /v1/u/<owner>/start|stop|destroy|status) starts and stops that process. The
// "outdated" cloud bridge is R with mcp_recall_v1 removed from its stored hello
// features (bridges.capabilities_json), as an image older than v0.5.172 reports.
//
// Prints one RESULT JSON line per scenario and writes results.json to the root.
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { randomBytes } from 'node:crypto';
import { spawn, spawnSync, type ChildProcess } from 'node:child_process';
import { nativeMcpHub, eventually, pause } from '../helpers/nativeMcpAcceptance.ts';
import { freePort } from './hubOidc.mjs';

type Reply = { error: boolean; text: string };
type Result = { scenario: string; req: string; calls: string[]; response: string; expected: string; pass: boolean; ms: number; simulated_remote: boolean; evidence: string[] };
// The read scopes of the acceptance grant (tests/e2e/mcp_control_plane_e2e.ts); bridges.list needs mcp:instances:read.
const scope = 'mcp:chains mcp:tasks:read mcp:agents:read mcp:instances:read mcp:memories:read mcp:projects:read mcp:issues:read mcp:artifacts:read';
const LOG_PATTERN = /mcp|device_job|late bridge reply|refus|cloud bridge|remote|vault (un)?locked|keyring|fake-worker/i;

async function main() {
  // The fake Worker listens before the hub starts: the hub reads its URL at boot.
  const workerPort = await freePort();
  const workerKey = randomBytes(32).toString('hex');
  const workerLog: string[] = [];
  let onStart: () => void = () => {}; let onStop: () => void = () => {}; let remoteRunning = () => false;
  let startCount = 0;
  const worker = http.createServer((req, res) => {
    const send = (status: number, body: unknown) => { res.writeHead(status, { 'Content-Type': 'application/json' }); res.end(JSON.stringify(body)); };
    if (req.headers.authorization !== 'Bearer ' + workerKey) return send(401, { error: 'unauthorized' });
    const m = /^\/v1\/u\/([^/]+)\/(start|stop|destroy|status)$/.exec(req.url || '');
    if (!m) return send(404, { error: 'not_found' });
    workerLog.push(`fake-worker: ${req.method} ${m[2]} at ${new Date().toISOString()}`);
    req.resume();
    req.on('end', () => {
      if (m[2] === 'start') { startCount++; onStart(); return send(200, { state: 'running', start_id: 's' + startCount, boot_verifier: 'v' }); }
      if (m[2] === 'stop' || m[2] === 'destroy') { onStop(); return send(200, { state: 'stopped' }); }
      send(200, { state: remoteRunning() ? 'running' : 'stopped', start_id: 's' + startCount, boot_verifier: 'v', enrolled: true, state_lost: false, last_restore: '', generation: 1 });
    });
  });
  await new Promise<void>(resolve => worker.listen(workerPort, '127.0.0.1', resolve));
  const h = await nativeMcpHub({ hubEnv: { HEIMDALL_REMOTE_WORKER_URL: `http://127.0.0.1:${workerPort}`, HEIMDALL_REMOTE_WORKER_KEY: workerKey } });
  const results: Result[] = [];
  const bin = process.env.HEIMDALL_E2E_BRIDGE_BIN!;
  const hubLog = path.join(h.root, 'hub.log');
  const db = path.join(h.root, 'hub.db');
  const sql = (statement: string) => { const r = spawnSync('sqlite3', ['-cmd', '.timeout 5000', db, statement], { encoding: 'utf8' }); if (r.status !== 0) throw new Error('sqlite3: ' + r.stderr); return r.stdout.trim(); };
  const bridges: Bridge[] = [];

  type Bridge = { name: string; id: string; log: string; start: (extra?: Record<string, string>) => void; stop: () => Promise<void>; running: () => boolean };
  const enroll = async (name: string): Promise<Bridge> => {
    const dir = path.join(h.root, 'bridge-' + name); fs.mkdirSync(dir);
    const home = path.join(dir, 'home'); fs.mkdirSync(home);
    const env: NodeJS.ProcessEnv = { ...process.env, HOME: home, USERPROFILE: home, XDG_CONFIG_HOME: path.join(home, '.config'), PATH: path.join(h.root, 'bin') + path.delimiter + (process.env.PATH || '') };
    for (const key of Object.keys(env)) if (key.startsWith('HEIMDALL_') && !key.startsWith('HEIMDALL_E2E_')) delete env[key];
    Object.assign(env, { HAM_TLS_CA_FILE: h.certFile, HEIMDALL_KEYSTORE_DIR: path.join(dir, 'keystore') });
    const args = ['--config', path.join(dir, 'config.toml'), '--bridge-token-file', path.join(dir, 'bridge.token'), '--port', String(await freePort()), '--data-dir', path.join(dir, 'data'), '--local-endpoint-port', String(await freePort()), '--local-run-dir', path.join(dir, 'run')];
    let output = '';
    const enrolling = spawn(bin, ['enroll', '--hub', h.base, '--headless', ...args], { cwd: dir, env, stdio: ['ignore', 'pipe', 'pipe'] });
    enrolling.stdout!.on('data', b => output += b); enrolling.stderr!.on('data', b => output += b);
    const code = await eventually(async () => /^\s+([A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{2})\s*$/m.exec(output)?.[1], `bridge ${name} pairing code`)
      .catch(e => { throw new Error(e.message + '\nenroll output:\n' + output.slice(-3000)); });
    const id = await h.approveBridge(code);
    await eventually(async () => enrolling.exitCode !== null ? (enrolling.exitCode === 0 ? true : Promise.reject(new Error('enroll failed: ' + output))) : undefined, `bridge ${name} enrollment exit`);
    const log = path.join(h.root, `bridge-${name}.log`);
    let child: ChildProcess | undefined;
    const b: Bridge = {
      name, id, log,
      start(extra = {}) { const fd = fs.openSync(log, 'a', 0o600); fs.writeSync(fd, `--- start ${JSON.stringify(Object.keys(extra))} ${new Date().toISOString()}\n`); child = spawn(bin, args, { cwd: dir, env: { ...env, HEIMDALL_HAM_CTL_BIN: process.env.HEIMDALL_E2E_CTL_BIN, ...extra }, stdio: ['ignore', fd, fd] }); fs.closeSync(fd); },
      async stop() { if (!child || child.exitCode !== null) return; child.kill('SIGTERM'); for (let i = 0; i < 150 && child.exitCode === null; i++) await pause(100); if (child.exitCode === null) child.kill('SIGKILL'); },
      running: () => !!child && child.exitCode === null,
    };
    bridges.push(b); return b;
  };
  const status = async (id: string) => { const r = await h.request('GET', '/api/v1/bridges'); const rows = r.data?.bridges ?? r.data; return rows.find((b: any) => b.bridge_id === id); };
  const online = (b: Bridge) => eventually(async () => (await status(b.id))?.status === 'online' ? true : undefined, `bridge ${b.name} online`, 60000);
  const offline = (b: Bridge) => eventually(async () => (await status(b.id))?.status !== 'online' ? true : undefined, `bridge ${b.name} offline`, 60000);

  try {
    const L = await enroll('local');
    // R is enrolled now but never run until the fake Worker's /start (see header).
    const R = await enroll('cloud');
    onStart = () => { if (!R.running()) R.start(); }; onStop = () => { void R.stop(); }; remoteRunning = R.running;
    L.start(); await online(L);

    const device = await h.grant(scope, 'device');
    const hosted = await h.grant(scope, 'hosted');
    const mark = () => ({ hub: fs.statSync(hubLog).size, logs: bridges.map(b => fs.existsSync(b.log) ? fs.statSync(b.log).size : 0), worker: workerLog.length });
    const tail = (file: string, offset: number) => fs.existsSync(file) ? fs.readFileSync(file).subarray(offset).toString('utf8').split('\n').filter(l => LOG_PATTERN.test(l)).slice(-10) : [];
    const call = async (token: string, name: string, args: unknown): Promise<Reply> => {
      const r = await h.rpc(token, 'tools/call', { name, arguments: args });
      return { error: !!(r.json.result?.isError || r.json.error), text: String(r.json.result?.content?.[0]?.text ?? r.json.error?.message ?? '') };
    };
    const run = async (scenario: string, req: string, token: string, name: string, args: unknown, expected: string, ok: (r: Reply, ms: number) => boolean, simulated = false) => {
      const m = mark(); const t0 = Date.now();
      const r = await call(token, name, args);
      const ms = Date.now() - t0; await pause(400);
      const evidence = [...tail(hubLog, m.hub).map(l => 'hub: ' + l), ...bridges.flatMap((b, i) => tail(b.log, m.logs[i]).map(l => `bridge-${b.name}: ` + l)), ...workerLog.slice(m.worker)];
      const row: Result = { scenario, req, calls: [`${name} ${JSON.stringify(args)}`], response: r.text.length > 500 ? r.text.slice(0, 500) + '…' : r.text, expected, pass: ok(r, ms), ms, simulated_remote: simulated, evidence };
      results.push(row); console.log('RESULT ' + JSON.stringify(row));
      return r;
    };
    const success = (r: Reply) => !r.error;
    const recall = { query: 'synthetic acceptance', limit: 5 };
    // recall words a signed refusal as plain words without the bridge_refused: code (mcp_recall_error).
    const LOCKED = "recall_unavailable: your Ninjy bridge's vault is locked; ";

    // 1. Bridge online, unlocked (U1 baseline): device reads succeed.
    await run('1 bridge online: recall.search', 'NMU-3', device, 'recall.search', recall, 'success (signed result)', success);
    await run('1 bridge online: bridges.list', 'NMU-3', device, 'bridges.list', {}, 'success, local bridge listed', r => !r.error && r.text.includes(L.id));
    await run('1 bridge online: artifacts.list', 'NMU-3', device, 'artifacts.list', {}, 'success', success);

    // 2. Bridge dropped mid-session and back: same token, no reconnect (U1, NMU-5).
    await L.stop(); await offline(L);
    await run('2a bridge dropped: recall.search', 'NMU-6', device, 'recall.search', recall, 'recall_unavailable: no unlocked Ninjy bridge ... online; use chains.list ...', r => r.error && r.text.startsWith('recall_unavailable: no unlocked Ninjy bridge'));
    await run('2a bridge dropped: bridges.list', 'NMU-6 (U4)', device, 'bridges.list', {}, 'public fields without labels, warning names the device error', r => !r.error && r.text.includes(L.id) && /no_eligible_device/.test(r.text));
    L.start(); await online(L);
    await run('2b bridge back, same connection: recall.search', 'NMU-5', device, 'recall.search', recall, 'success with the same token, no reconnect', success);
    await run('2b bridge back, same connection: artifacts.list', 'NMU-5', device, 'artifacts.list', {}, 'success with the same token', success);

    // 3. Bridge online but its vault locked (keyring unreadable): signed refusal.
    await L.stop(); await offline(L);
    L.start({ HEIMDALL_VAULT_KEYRING: 'not-a-keyring' }); await online(L);
    await run('3 bridge locked: recall.search', 'NMU-6', device, 'recall.search', recall, LOCKED + 'unlock Ninjy on that machine, then retry (< 10 s)', (r, ms) => r.error && r.text.startsWith(LOCKED) && ms < 10000);
    await run('3 bridge locked: artifacts.list', 'NMU-6', device, 'artifacts.list', {}, 'bridge_refused:vault_locked: ...', r => r.error && r.text.startsWith('bridge_refused:vault_locked:'));

    // 4. No bridge at all (no remote either).
    await L.stop(); await offline(L);
    await run('4 no bridge at all: recall.search', 'NMU-6', device, 'recall.search', recall, 'recall_unavailable: no unlocked Ninjy bridge that can search is online; use chains.list ...', r => r.error && r.text.startsWith('recall_unavailable: no unlocked Ninjy bridge') && r.text.includes('chains.list'));
    await run('4 no bridge at all: artifacts.list', 'NMU-6', device, 'artifacts.list', {}, 'no_eligible_device: ... unlock Ninjy on one of your devices, then retry', r => r.error && r.text.startsWith('no_eligible_device:'));

    // 5. Hosted-grant connection calling recall.search (U3).
    await run('5 hosted grant: recall.search', 'NMU-6 (U3)', hosted, 'recall.search', recall, "recall_unavailable: this connection uses hosted decryption; ... reconnect without 'Allow hosted decryption'", r => r.error && r.text.includes('uses hosted decryption'));
    await run('5 hosted grant: artifacts.list (control)', 'NMU-6', hosted, 'artifacts.list', {}, 'success (hosted path unchanged)', success);

    // 6. Cloud bridge asleep (U2): own bridge online but locked, so it refuses;
    //    the hub falls through, wakes the (simulated) cloud bridge and answers.
    const now = new Date().toISOString().replace(/\.\d+Z$/, 'Z');
    sql(`UPDATE bridges SET kind = 'remote' WHERE bridge_id = '${R.id}'; INSERT INTO remote_bridges (owner_user_id, bridge_id, state, last_reason, created_at, updated_at) VALUES ('${h.owner}', '${R.id}', 'sleeping', 'nmu-f6 simulated cloud bridge', '${now}', '${now}');`);
    L.start({ HEIMDALL_VAULT_KEYRING: 'not-a-keyring' }); await online(L);
    const asleep = await run('6a cloud asleep, own bridge locked: recall.search', 'NMU-4', device, 'recall.search', recall, 'cloud bridge woken once; success in this call, or the starting hint then success on retry', (r, ms) => success(r) || /cloud bridge is starting|connected but not ready/.test(r.text), true);
    await eventually(async () => (await status(R.id))?.status === 'online' ? true : undefined, 'simulated cloud bridge online', 60000);
    if (asleep.error) await run('6b cloud bridge now up: recall.search retry', 'NMU-4', device, 'recall.search', recall, 'success from the cloud bridge', success, true);
    await run('6c cloud up, own bridge locked: artifacts.list', 'NMU-4', device, 'artifacts.list', {}, 'success from the cloud bridge', success, true);
    const transitions = sql(`SELECT from_state || '->' || to_state || ' (' || reason || ')' FROM remote_bridge_transitions WHERE owner_user_id = '${h.owner}' ORDER BY id;`);
    console.log('TRANSITIONS ' + JSON.stringify(transitions.split('\n')));
    console.log('WORKER_STARTS ' + startCount);

    // 7. Cloud bridge outdated (feature missing): connected, without mcp_recall_v1.
    const caps = sql(`SELECT capabilities_json FROM bridges WHERE bridge_id = '${R.id}';`);
    const parsed = JSON.parse(caps || '{}');
    const strip = (v: any): any => Array.isArray(v) ? v.filter(x => x !== 'mcp_recall_v1').map(strip) : v && typeof v === 'object' ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, strip(x)])) : v;
    const outdated = JSON.stringify(strip(parsed));
    if (!caps.includes('mcp_recall_v1')) throw new Error('cloud bridge capabilities have no mcp_recall_v1 to remove: ' + caps.slice(0, 300));
    sql(`UPDATE bridges SET capabilities_json = '${outdated.replace(/'/g, "''")}' WHERE bridge_id = '${R.id}';`);
    await run('7 cloud outdated (no mcp_recall_v1), own bridge locked: recall.search', 'NMU-4/6', device, 'recall.search', recall, 'recall_unavailable: your cloud bridge needs an update before it can do this ... at once (< 3 s)', (r, ms) => r.error && r.text.includes('your cloud bridge needs an update') && ms < 3000, true);
    console.log('CAPS_AFTER ' + (sql(`SELECT capabilities_json FROM bridges WHERE bridge_id = '${R.id}';`).includes('mcp_recall_v1') ? 'restored by a hello' : 'still without mcp_recall_v1'));
  } finally {
    fs.writeFileSync(path.join(h.root, 'results.json'), JSON.stringify(results, null, 2), { mode: 0o600 });
    console.log('ROOT ' + h.root);
    for (const b of bridges) await b.stop();
    worker.close();
    await h.close();
  }
  const failed = results.filter(r => !r.pass);
  console.log(`SUMMARY ${results.length - failed.length}/${results.length} pass`);
  if (failed.length) process.exitCode = 1;
}

main().catch(error => { console.error('FAIL ' + (error.stack || error.message)); process.exit(1); });
