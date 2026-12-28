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

  type Bridge = { name: string; id: string; log: string; start: (extra?: Record<string, string>) => void; stop: () => Promise<void>; running: () => boolean; signal: (s: NodeJS.Signals) => void };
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
      async stop() { if (!child || child.exitCode !== null) return; child.kill('SIGCONT'); child.kill('SIGTERM'); for (let i = 0; i < 150 && child.exitCode === null; i++) await pause(100); if (child.exitCode === null) child.kill('SIGKILL'); },
      running: () => !!child && child.exitCode === null,
      // SIGSTOP freezes the process with its hub socket still open (a slow bridge).
      signal(s) { if (child && child.exitCode === null) child.kill(s); },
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
    const evidenceSince = (m: ReturnType<typeof mark>) => [...tail(hubLog, m.hub).map(l => 'hub: ' + l), ...bridges.flatMap((b, i) => tail(b.log, m.logs[i]).map(l => `bridge-${b.name}: ` + l)), ...workerLog.slice(m.worker)];
    const record = (row: Result) => { results.push(row); console.log('RESULT ' + JSON.stringify(row)); };
    const clip = (text: string) => text.length > 500 ? text.slice(0, 500) + '…' : text;
    // during(): runs after the call is sent and before it is awaited (e.g. SIGCONT a stopped bridge).
    const run = async (scenario: string, req: string, token: string, name: string, args: unknown, expected: string, ok: (r: Reply, ms: number, evidence: string[]) => boolean, simulated = false, during?: () => Promise<void>) => {
      const m = mark(); const t0 = Date.now();
      const pending = call(token, name, args);
      if (during) await during();
      const r = await pending;
      const ms = Date.now() - t0; await pause(400);
      const evidence = evidenceSince(m);
      record({ scenario, req, calls: [`${name} ${JSON.stringify(args)}`], response: clip(r.text), expected, pass: ok(r, ms, evidence), ms, simulated_remote: simulated, evidence });
      return r;
    };
    // Several calls in parallel on one token, as a connector does when a session starts.
    const burst = async (scenario: string, req: string, token: string, list: [string, unknown][], expected: string, ok: (rs: Reply[], ms: number) => boolean, during?: () => Promise<void>) => {
      const m = mark(); const t0 = Date.now();
      const pending = Promise.all(list.map(([name, args]) => call(token, name, args)));
      if (during) await during();
      const rs = await pending;
      const ms = Date.now() - t0; await pause(400);
      record({ scenario, req, calls: list.map(([name, args]) => `${name} ${JSON.stringify(args)}`), response: rs.map((r, i) => `${list[i][0]}: ${r.error ? 'ERROR ' + clip(r.text) : 'ok'}`).join(' | '), expected, pass: ok(rs, ms), ms, simulated_remote: false, evidence: evidenceSince(m) });
    };
    const check = (scenario: string, req: string, expected: string, observed: string, pass: boolean, simulated = false) => record({ scenario, req, calls: [], response: observed, expected, pass, ms: 0, simulated_remote: simulated, evidence: [] });
    const waitOr = async (label: string, fn: () => Promise<unknown>) => { try { await fn(); return true; } catch (e: any) { check(label, '-', 'reached', 'timeout: ' + e.message, false); return false; } };
    const success = (r: Reply) => !r.error;
    const recall = { query: 'synthetic acceptance', limit: 5 };
    // recall words a signed refusal as plain words without the bridge_refused: code (mcp_recall_error).
    const LOCKED = "recall_unavailable: your Ninjy bridge's vault is locked; ";

    // 1. Bridge online, unlocked (U1 baseline): device reads succeed.
    await run('1 bridge online: recall.search', 'NMU-3', device, 'recall.search', recall, 'success (signed result)', success);
    await run('1 bridge online: bridges.list', 'NMU-3', device, 'bridges.list', {}, 'success, local bridge listed', r => !r.error && r.text.includes(L.id));
    await run('1 bridge online: artifacts.list', 'NMU-3', device, 'artifacts.list', {}, 'success', success);

    // 1d. U1 itself: the bridge is online but answers late (> 1.5 s). SIGSTOP keeps
    //     its hub socket open; SIGCONT after 2.5 s lets it answer. Unfixed main
    //     stopped waiting at 1.5 s and dropped the late reply (F1, REQ-NMU-3).
    const STALL_MS = 2500;
    const stall = async () => { await pause(STALL_MS); L.signal('SIGCONT'); };
    const slow = (r: Reply, ms: number) => !r.error && ms > 1500;
    L.signal('SIGSTOP');
    await run('1d bridge online but slow (2.5 s stall): artifacts.list', 'NMU-3 (U1/F1)', device, 'artifacts.list', {}, 'success after the stall (ms > 1500), late reply used', slow, false, stall);
    L.signal('SIGSTOP');
    await run('1d bridge online but slow (2.5 s stall): recall.search', 'NMU-3 (U1/F1)', device, 'recall.search', recall, 'success after the stall (ms > 1500)', slow, false, stall);

    // 1e/1f. U1 session start: four list calls plus recall.search at once on one
    //        token (the 19:11 burst), first with a fast bridge, then with the bridge
    //        stalled 2.5 s so every job queues at once (F2 MCP lane, F1 wait).
    const session: [string, unknown][] = [['artifacts.list', {}], ['bridges.list', {}], ['memories.list', {}], ['issues.list', {}], ['recall.search', recall]];
    const allOk = (rs: Reply[]) => rs.every(r => !r.error);
    await burst('1e burst of 5 parallel device calls', 'NMU-3 (U1/F2)', device, session, 'all 5 succeed', allOk);
    L.signal('SIGSTOP');
    await burst('1f burst of 5 parallel device calls, bridge stalled 2.5 s', 'NMU-3 (U1/F1+F2)', device, session, 'all 5 succeed after the stall', (rs, ms) => allOk(rs) && ms > 1500, stall);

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
    // A PASS is tied to its evidence: the local bridge refused and the cloud bridge ran the job.
    const cloudAnswered = (e: string[]) => e.some(l => l.startsWith('bridge-cloud: mcp: job ran'));
    const localRefused = (e: string[]) => e.some(l => l.startsWith('bridge-local: mcp: connector request refused: vault_locked'));
    const asleep = await run('6a cloud asleep, own bridge locked: recall.search', 'NMU-4', device, 'recall.search', recall, 'local refuses vault_locked, cloud bridge woken and answers (success in this call, or the starting hint then success on retry)', (r, _ms, e) => localRefused(e) && ((success(r) && cloudAnswered(e)) || /cloud bridge is starting|connected but not ready/.test(r.text)), true);
    const cloudUp = await waitOr('6 simulated cloud bridge comes online', () => eventually(async () => (await status(R.id))?.status === 'online' ? true : undefined, 'simulated cloud bridge online', 60000));
    if (asleep.error && cloudUp) await run('6b cloud bridge now up: recall.search retry', 'NMU-4', device, 'recall.search', recall, 'success from the cloud bridge', (r, _ms, e) => success(r) && cloudAnswered(e), true);
    await run('6c cloud up, own bridge locked: artifacts.list', 'NMU-4', device, 'artifacts.list', {}, 'local refuses, cloud bridge answers', (r, _ms, e) => success(r) && localRefused(e) && cloudAnswered(e), true);
    const transitions = sql(`SELECT from_state || '->' || to_state || ' (' || reason || ')' FROM remote_bridge_transitions WHERE owner_user_id = '${h.owner}' ORDER BY id;`).split('\n').filter(Boolean);
    check('6 evidence: Worker /start calls', 'NMU-4', 'exactly 1', String(startCount), startCount === 1, true);
    check('6 evidence: remote_bridge_transitions', 'NMU-4', 'sleeping->starting (start_on_demand), then starting->connected (hello)', transitions.join(', '), transitions.includes('sleeping->starting (start_on_demand)') && transitions.includes('starting->connected (hello)') && transitions.indexOf('sleeping->starting (start_on_demand)') < transitions.indexOf('starting->connected (hello)'), true);

    // 7. Cloud bridge outdated (feature missing): connected, without mcp_recall_v1.
    const caps = cloudUp ? sql(`SELECT capabilities_json FROM bridges WHERE bridge_id = '${R.id}';`) : '';
    if (!caps.includes('mcp_recall_v1')) check('7 cloud outdated: setup', 'NMU-4/6', 'cloud bridge connected with mcp_recall_v1 to remove', clip(caps || 'cloud bridge never connected'), false, true);
    else {
      const strip = (v: any): any => Array.isArray(v) ? v.filter(x => x !== 'mcp_recall_v1').map(strip) : v && typeof v === 'object' ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, strip(x)])) : v;
      sql(`UPDATE bridges SET capabilities_json = '${JSON.stringify(strip(JSON.parse(caps))).replace(/'/g, "''")}' WHERE bridge_id = '${R.id}';`);
      await run('7 cloud outdated (no mcp_recall_v1), own bridge locked: recall.search', 'NMU-4/6', device, 'recall.search', recall, 'recall_unavailable: your cloud bridge needs an update before it can do this ... at once (< 3 s), no cloud job', (r, ms, e) => r.error && r.text.includes('your cloud bridge needs an update') && ms < 3000 && !cloudAnswered(e), true);
      check('7 evidence: stripped features held through the call', 'NMU-4/6', 'no mcp_recall_v1 in capabilities_json', sql(`SELECT capabilities_json FROM bridges WHERE bridge_id = '${R.id}';`).includes('mcp_recall_v1') ? 'restored by a hello' : 'still without mcp_recall_v1', !sql(`SELECT capabilities_json FROM bridges WHERE bridge_id = '${R.id}';`).includes('mcp_recall_v1'), true);
    }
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
