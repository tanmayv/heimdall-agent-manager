// EMB-6: semantic search end to end on a clean Linux host, on the release
// candidate binaries, against a THROWAWAY hub (ephemeral port, temp DB, mock OIDC):
//   1 enroll (pairing code -> /device/add approval -> first unseal) and install the
//     profile service from bundle A (`ham-bridge setup`);
//   1b seed a bridge-local agent token and SEED_CHAINS sealed task chains, and wait
//      until lexical recall finds them (mode lexical + semantic_unavailable while Off);
//   2 Settings switch: PUT /bridges/{id}/fleet/embedding {tier: small}, poll GET to
//     Ready (time to Ready, state timeline, peak RSS of ham-bridge + ham-embedding);
//   3 `ham-ctl recall` reports mode=hybrid and no semantic_unavailable;
//   4 hub-dispatched update to bundle B (newer version): new Bridge process, the
//     installed and running worker is B's, recall stays hybrid;
//   5 hub-dispatched rollback to bundle A (allow_downgrade): A's worker is back and
//     recall stays hybrid.
// It uses the REAL home and the systemd user manager, so run it only on a disposable
// host (CI runner, VM, or a systemd container), never on a workstation with a bridge.
// Recall needs a local agent token: the test writes one bridge-local token record for
// a synthetic instance id into the profile's own token store (test fixture only).
//
//   HEIMDALL_E2E_HUB_BIN=<ham-hub> HEIMDALL_E2E_NATS_BIN=<nats-server> \
//   HEIMDALL_E2E_BUNDLE_A=<dir> HEIMDALL_E2E_BUNDLE_B=<dir> [HEIMDALL_E2E_REPORT=<json>] \
//   node --import ./tests/helpers/vaultEndpointHarness.ts tests/e2e/bridge_semantic_e2e.mjs
// HEIMDALL_E2E_SEED_CHAINS=0 keeps the index empty (EMB-6 defect: the model is only
// fetched for a vector batch, so an empty bridge stays at "Downloading").
// A bundle dir holds ham-bridge, ham-ctl, ham-pty-host and ham-embedding[-baseline|-avx2].

import { startNats } from './natsServer.mjs';
import { spawn, spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { createDeviceIdentity, memoryDeviceStore } from '../../src/ui/utils/deviceIdentity.ts';
import { signedRequestHeaders } from '../../src/ui/utils/vaultRequestSigner.ts';
import { hubLogin, sessionHeaders, startMockOidc } from './hubOidc.mjs';
import { refuseLegacyInstall, scrubHeimdallEnv } from './realHomeGuard.mjs';
import { verifyDirectory } from '../../src/ui/utils/vaultDirectoryVerify.ts';
import { openVerifiedWrap } from '../../src/ui/utils/vaultKeyringWrap.ts';
import { importKeyring, serializeKeyringBytes } from '../../src/ui/utils/vaultKeyring.ts';
import { encryptVaultText } from '../../src/ui/utils/vaultCrypto.ts';
import { deliverKeyringToBridge } from '../../src/ui/utils/vaultBridgeDelivery.ts';
import { bridgeUnsealTargetFromRecord } from '../../src/ui/utils/vaultBridgeUnseal.ts';
import { buildBridgeApproval, buildGenesis, checkBridgeCodeInfo } from '../../src/ui/utils/vaultDeviceFlows.ts';
import { derivePairKeys, pairApproveMac, pairHubOrigin } from '../../src/ui/utils/vaultPairing.ts';
import { SEMANTIC_ON_TIER } from '../../src/ui/components/settings/semanticSearch.ts';

void pairHubOrigin;
const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const A = process.env.HEIMDALL_E2E_BUNDLE_A;
const B = process.env.HEIMDALL_E2E_BUNDLE_B;
const SEED_CHAINS = Number(process.env.HEIMDALL_E2E_SEED_CHAINS ?? 200);
const READY_TIMEOUT_MS = Number(process.env.HEIMDALL_E2E_READY_TIMEOUT_MS || 15 * 60_000);
const results = [];
const report = { host: { platform: process.platform, arch: process.arch, release: os.release(), cpus: os.cpus().length, mem_bytes: os.totalmem() }, steps: {} };
class CheckFailed extends Error {}
const expect = (cond, msg) => { if (!cond) throw new CheckFailed(msg); console.log(`    ok - ${msg}`); };
async function step(name, fn) {
  console.log(`\n== ${name}`);
  try { await fn(); results.push([name, 'PASS']); console.log(`PASS ${name}`); }
  catch (err) { results.push([name, 'FAIL']); console.log(`    not ok - ${err instanceof CheckFailed ? err.message : (err?.stack || err)}`); console.log(`FAIL ${name}`); }
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.once('error', reject);
    srv.listen(0, '127.0.0.1', () => { const { port } = srv.address(); srv.close(() => resolve(port)); });
  });
}
const digest = (file) => crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
const now = () => Date.now();

scrubHeimdallEnv();
if (process.platform !== 'linux') throw new Error('this e2e drives systemd --user; Linux only');
const ROOT = fs.mkdtempSync(path.join(os.tmpdir(), 'heimdall-semantic-'));
const HOME = os.homedir();
const ENV = { ...process.env };
refuseLegacyInstall(HOME);
const children = [];
const PROFILE_NAME = `sem${crypto.randomBytes(3).toString('hex')}`;
const STATE_ROOT = path.join(HOME, '.config', 'heimdall', 'bridges');
let P = null;
const WORKERS = ['ham-embedding', ...(process.arch === 'x64' ? ['ham-embedding-baseline', 'ham-embedding-avx2'] : [])];

function profileLayout(hub, name) {
  const u = new URL(hub.base);
  const service = `heimdall-bridge-${u.hostname.replace(/[^a-z0-9-]/g, '-')}-${u.port}_${name}`;
  return {
    service,
    dir: path.join(STATE_ROOT, service),
    config: path.join(STATE_ROOT, service, 'config.toml'),
    token: path.join(STATE_ROOT, service, 'bridge-token'),
    data: path.join(HOME, '.local', 'share', 'heimdall', 'bridges', service),
  };
}
const hubProfileArgs = (hub) => ['--hub', hub.base, '--profile', PROFILE_NAME];

async function startHub() {
  const dir = path.join(ROOT, 'hub');
  fs.mkdirSync(dir, { recursive: true });
  const port = await freePort();
  const log = fs.openSync(path.join(dir, 'hub.log'), 'w');
  const nats = await startNats(dir);
  children.push({ kill: nats.kill });
  const mock = await startMockOidc();
  children.push({ kill: mock.stop });
  const base = `http://127.0.0.1:${port}`;
  const migrations = path.join(REPO_ROOT, 'src', 'hub', 'repository', 'sqlite', 'migrations');
  const child = spawn(process.env.HEIMDALL_E2E_HUB_BIN, ['--listen', `127.0.0.1:${port}`, '--db', path.join(dir, 'hub.db'), '--migrations-dir', migrations, '--ui-origin', base],
    { cwd: dir, env: { ...ENV, ...mock.hubEnv(base), ...nats.hubEnv, HEIMDALL_UPDATE_CATALOG_OFFLINE: '1', HEIMDALL_UPDATE_MANIFEST_PATH: path.join(dir, 'update-manifest.json') }, stdio: ['ignore', log, log] });
  children.push(child);
  for (const deadline = now() + 30_000; ;) {
    try { if ((await fetch(`${base}/api/v1/health`)).ok) break; } catch { /* starting */ }
    if (now() > deadline) throw new Error('hub did not start');
    await sleep(150);
  }
  return { base, dir };
}

async function http(acct, method, p, { body, headers = {} } = {}) {
  const h = { ...sessionHeaders(acct.session, acct.base), ...headers };
  const text = body === undefined ? undefined : JSON.stringify(body);
  if (text !== undefined) h['Content-Type'] = 'application/json';
  const res = await fetch(`${acct.base}${p}`, { method, headers: h, body: text });
  const raw = await res.text();
  let json = null;
  try { json = JSON.parse(raw); } catch { /* not JSON */ }
  return { status: res.status, data: json?.data, raw };
}

async function account(hub, user) {
  const acct = { base: hub.base, session: await hubLogin(hub.base, user) };
  const userId = (await http(acct, 'GET', '/api/v1/me')).data.user_id;
  const identity = await createDeviceIdentity(memoryDeviceStore(), userId);
  const g = await http(acct, 'POST', '/api/v1/vault/directory/genesis', { body: await buildGenesis(identity, `e2e approver ${user}`) });
  if (g.status !== 201) throw new Error(`genesis ${g.status} ${g.raw}`);
  const signed = async (m, p, b = '') => signedRequestHeaders({ deviceId: identity.deviceId, signPrivateKey: identity.signPrivateKey }, userId, m, p, b);
  const chain = async () => verifyDirectory((await http(acct, 'GET', '/api/v1/vault/directory')).data, userId, null);
  const self = await http(acct, 'GET', '/api/v1/vault/devices/self', { headers: await signed('GET', '/api/v1/vault/devices/self') });
  const parsed = await openVerifiedWrap(self.data.wrap, { userId, recipientDeviceId: identity.deviceId, recipientEcdhPrivate: identity.ecdhPrivateKey, chain: await chain() });
  const keyringBytes = serializeKeyringBytes(parsed);
  for (const e of parsed.entries) e.key.fill(0);
  return { ...acct, userId, identity, chain, keyringBytes };
}

// `ham-bridge enroll` into the profile, approved like /device/add (see bridge_lifecycle_e2e.mjs).
async function enroll(hub, acct, bridgeBin) {
  fs.mkdirSync(P.dir, { recursive: true });
  let out = '';
  const args = ['enroll', '--hub', hub.base, '--headless', '--config', P.config, '--bridge-token-file', P.token, '--port', String(await freePort()), '--data-dir', P.data];
  const child = spawn(bridgeBin, args, { cwd: ROOT, env: ENV, stdio: ['ignore', 'pipe', 'pipe'] });
  children.push(child);
  child.stdout.on('data', (d) => { out += d; });
  child.stderr.on('data', (d) => { out += d; });
  const exited = new Promise((r) => child.once('exit', (code) => r(code)));
  let code = null;
  for (const deadline = now() + 60_000; !code; await sleep(100)) {
    code = (/^\s+([A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{2})\s*$/m.exec(out) || [])[1] ?? null;
    if (now() > deadline) throw new CheckFailed(`no pairing code printed:\n${out}`);
  }
  const salts = await http(acct, 'POST', '/api/v1/device/pair-salts', { body: {} });
  const tried = [];
  for (const c of (salts.data?.candidates ?? []).filter((x) => x.kind === 'bridge')) {
    tried.push({ salt: c.pair_salt, keys: await derivePairKeys(code, { kind: 'bridge', userId: '', hubOrigin: c.pair_hub_origin, pairSalt: c.pair_salt }) });
  }
  const ver = await http(acct, 'POST', '/api/v1/device/verify', { body: { pair_lookups: tried.map((c) => c.keys.lookup) } });
  const keys = tried.find((c) => c.salt === ver.data?.pair_salt)?.keys;
  expect(ver.status === 200 && ver.data.kind === 'bridge' && keys, `the typed code resolves the bridge (${ver.status})`);
  await checkBridgeCodeInfo(ver.data, keys);
  const { vault_approval, statement } = await buildBridgeApproval(acct.identity, await acct.chain(), ver.data, P.service);
  const appr = await http(acct, 'POST', '/api/v1/device/approve', { body: { pair_lookup: keys.lookup, approve: true, vault_approval, new_bridge_label: 'semantic-e2e' } });
  const bridgeId = appr.data?.hub_observed?.bridge_id;
  expect(appr.status === 200 && bridgeId, `approved -> ${bridgeId} (${appr.status})`);
  let target = null;
  for (const deadline = now() + 30_000; ; await sleep(250)) {
    const pk = await http(acct, 'GET', `/api/v1/bridges/${bridgeId}/public-key?enrollment=1`);
    if (pk.status === 200 && pk.data?.unseal_key_signature) { target = bridgeUnsealTargetFromRecord(bridgeId, pk.data); break; }
    if (now() > deadline) throw new CheckFailed(`the enrolling bridge never connected:\n${out}`);
  }
  const after = await acct.chain();
  const pairMac = await pairApproveMac(keys, statement, after.rootSignPub);
  await deliverKeyringToBridge(bridgeId, after, {
    fetchTarget: async () => target,
    dispatch: async (id, payload) => {
      const r = await http(acct, 'POST', `/api/v1/bridges/${id}/unseal`, { body: payload });
      if (r.status !== 200 || r.data?.ok === false) throw new Error(`unseal refused: ${r.status} ${r.raw}`);
      return r.data;
    },
    withKeyringBytes: async (fn) => { const b = Uint8Array.from(acct.keyringBytes); try { return await fn(b); } finally { b.fill(0); } },
  }, { enrollment: true, identityPublicKey: ver.data.bridge_identity_public_key, expectedPublicKey: target.publicKey, extra: { enrollment: true, expected_public_key: target.publicKey, pair_mac: pairMac } });
  const exitCode = await Promise.race([exited, sleep(180_000).then(() => 'timeout')]);
  expect(/bridge enroll SUCCESS/.test(out) && exitCode === 0, `ham-bridge enroll reports SUCCESS and exits 0 (exit ${exitCode})${exitCode === 0 ? '' : '\n' + out}`);
  return bridgeId;
}

async function bridgeRow(acct, id) {
  const r = await http(acct, 'GET', '/api/v1/bridges');
  const rows = Array.isArray(r.data) ? r.data : (r.data?.bridges ?? []);
  return rows.find((b) => b.bridge_id === id) || {};
}
const isOnline = (b) => b.status === 'online' || b.runtime_connected === true;
const runtimeStatus = () => { try { return JSON.parse(fs.readFileSync(path.join(P.dir, 'runtime-status.json'), 'utf8')); } catch { return {}; } };
async function waitNewProcess(acct, id, beforePid, label, ms = 180_000) {
  for (const deadline = now() + ms; ; await sleep(500)) {
    const b = await bridgeRow(acct, id);
    if (b.update_status === 'failed') throw new CheckFailed(`${label}: hub reports update failed: ${b.update_error || b.update_message}`);
    const st = runtimeStatus();
    if (st.pid && st.pid !== beforePid && st.connected && isOnline(b)) return { st, row: b };
    if (now() > deadline) throw new CheckFailed(`${label}: no reconnected new Bridge process (status ${b.update_status}: ${b.update_message || ''} ${b.update_error || ''})`);
  }
}

// --- process sampling ---------------------------------------------------------
// The worker sets PR_SET_DUMPABLE 0 (it holds plaintext), so /proc/<pid>/exe is not
// readable for it: identify processes by comm, cmdline and parent instead.
function procs() {
  const out = [];
  for (const pid of fs.readdirSync('/proc').filter((d) => /^\d+$/.test(d))) {
    let comm = '';
    let status = '';
    let argv0 = '';
    try {
      comm = fs.readFileSync(`/proc/${pid}/comm`, 'utf8').trim();
      if (comm !== 'ham-bridge' && !comm.startsWith('ham-embedding')) continue;
      status = fs.readFileSync(`/proc/${pid}/status`, 'utf8');
      argv0 = fs.readFileSync(`/proc/${pid}/cmdline`, 'utf8').split('\0')[0];
    } catch { continue; }
    const field = (k) => Number((new RegExp(`^${k}:\\s+(\\d+)`, 'm').exec(status) || [])[1] || 0);
    out.push({ pid: Number(pid), ppid: field('PPid'), comm, argv0, rss: field('VmRSS') * 1024, hwm: field('VmHWM') * 1024 });
  }
  return out;
}
function startSampler() {
  const s = { peakTotal: 0, peakByKind: {}, workers: new Map(), samples: 0 };
  const tick = () => {
    const bridge = runtimeStatus().pid;
    const ps = procs().filter((p) => p.pid === bridge || (p.comm.startsWith('ham-embedding') && p.ppid === bridge));
    let total = 0;
    for (const p of ps) {
      const kind = p.comm.startsWith('ham-embedding') ? 'ham-embedding' : 'ham-bridge';
      total += p.rss;
      s.peakByKind[kind] = Math.max(s.peakByKind[kind] || 0, p.hwm, p.rss);
      if (kind === 'ham-embedding') s.workers.set(p.pid, { ppid: p.ppid, argv0: p.argv0 });
    }
    s.peakTotal = Math.max(s.peakTotal, total);
    s.samples += 1;
  };
  tick();
  const timer = setInterval(tick, 50);
  return { s, stop: () => { clearInterval(timer); tick(); return s; } };
}
// Peak memory of the whole service cgroup (Bridge + every worker child) since it started.
function cgroupPeak() {
  const cg = spawnSync('systemctl', ['--user', 'show', '-p', 'ControlGroup', '--value', `${P.service}.service`], { encoding: 'utf8' }).stdout.trim();
  try { return Number(fs.readFileSync(`/sys/fs/cgroup${cg}/memory.peak`, 'utf8').trim()); } catch { return 0; }
}
const peaks = (s) => ({ sampled_total: mb(s.peakTotal), ...Object.fromEntries(Object.entries(s.peakByKind).map(([k, v]) => [k, mb(v)])), service_cgroup_peak: mb(cgroupPeak()) });
const mb = (n) => Math.round((n / 1048576) * 10) / 10;

// --- semantic switch + recall ---------------------------------------------------
const embeddingPath = (id) => `/api/v1/bridges/${encodeURIComponent(id)}/fleet/embedding`;
async function waitReady(acct, id, label) {
  const timeline = [];
  let last = '';
  const t0 = now();
  for (const deadline = t0 + READY_TIMEOUT_MS; ; await sleep(1000)) {
    const r = await http(acct, 'GET', embeddingPath(id));
    const d = r.data || {};
    const key = `${d.state}/${d.status}`;
    if (key !== last) { timeline.push({ t_ms: now() - t0, state: d.state, status: d.status, last_error: d.last_error || '' }); console.log(`    ${label} +${now() - t0}ms state=${d.state} status=${d.status} ${d.last_error || ''}`); last = key; }
    if (d.state === 'ready') return { ms: now() - t0, timeline, reply: d };
    if (d.state === 'error' || d.state === 'unsupported') throw new CheckFailed(`${label}: ${d.state} ${d.last_error || ''}`);
    if (now() > deadline) throw new CheckFailed(`${label}: not Ready after ${READY_TIMEOUT_MS} ms (${key})`);
  }
}

// One bridge-local agent token for a synthetic instance, in this profile's own store.
// The store is read at start, so the caller restarts the service afterwards.
const TOKEN = `hlat_e2e_${crypto.randomBytes(12).toString('hex')}`;
function findFile(dir, name, depth = 6) {
  if (depth < 0 || !fs.existsSync(dir)) return '';
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, e.name);
    if (e.isFile() && e.name === name) return full;
    if (e.isSocket?.() && e.name === name) return full;
    if (e.isDirectory()) { const f = findFile(full, name, depth - 1); if (f) return f; }
  }
  return '';
}
function seedAgentToken() {
  // bridge_agent_token_store_path: <data>/bridge/<slug of --local-run-dir>/local-tokens.jsonl
  const runDir = path.join(P.data, 'run');
  const dir = path.join(P.data, 'bridge', runDir.replace(/[^A-Za-z0-9._-]/g, '_'));
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const store = path.join(dir, 'local-tokens.jsonl');
  const hash = `sha1:${crypto.createHash('sha1').update(TOKEN).digest('hex')}`;
  const rec = { token_hash: hash, agent_instance_id: 'inst_e2e_semantic', instance_token: '', role: 'agent', issued_at_unix_ms: now(), rotated_at_unix_ms: 0, invalidated_at_unix_ms: 0, run_count: 0 };
  fs.appendFileSync(store, `${JSON.stringify(rec)}\n`, { mode: 0o600 });
  return store;
}
// Synthetic sealed corpus: varied engineering notes, one per chain.
const TOPICS = ['database migration', 'bridge update rollback', 'vault key rotation', 'search ranking', 'voice transcription', 'release packaging', 'agent scheduling', 'UI layout on phones', 'webhook retries', 'memory budget'];
const VERBS = ['Investigate', 'Fix', 'Document', 'Speed up', 'Add tests for', 'Refactor', 'Plan', 'Review'];
const DETAILS = ['after the last deploy', 'for macOS bridges', 'when the vault is locked', 'under heavy load', 'for new users', 'behind a proxy', 'on slow disks', 'during auto-update'];
function corpusItem(i) {
  const topic = TOPICS[i % TOPICS.length];
  const title = `${VERBS[(i * 7) % VERBS.length]} ${topic} ${DETAILS[(i * 3) % DETAILS.length]} (#${i})`;
  const description = `Notes ${i}: the ${topic} work ${DETAILS[(i * 5) % DETAILS.length]}. Keep the change small, measure before and after, and record what failed so the next attempt does not repeat it.`;
  return { title, description };
}
async function seedChains(acct, n) {
  const keyring = await importKeyring(Uint8Array.from(acct.keyringBytes), acct.userId);
  for (let i = 0; i < n; i += 1) {
    const { title, description } = corpusItem(i);
    const r = await http(acct, 'POST', '/api/v1/task-chains', { body: { title: await encryptVaultText(title, keyring), description: await encryptVaultText(description, keyring), kind: 'mixed_work' } });
    if (r.status !== 201 && r.status !== 200) throw new CheckFailed(`create chain ${i}: ${r.status} ${r.raw.slice(0, 300)}`);
  }
}
function bridgeSocket() {
  const sock = findFile(P.data, 'bridge.sock');
  if (!sock) throw new CheckFailed(`no bridge.sock under ${P.data}`);
  return sock;
}
function recall(ctlBin, query) {
  const r = spawnSync(ctlBin, ['recall', query, '--limit', '5', '--token-budget', '2000'],
    { env: { ...ENV, HEIMDALL_BRIDGE_ENDPOINT: `unix:${bridgeSocket()}`, HEIMDALL_AGENT_TOKEN: TOKEN }, encoding: 'utf8', timeout: 60_000 });
  let json = null;
  try { json = JSON.parse(r.stdout); } catch { /* not JSON */ }
  const data = json?.data?.data ?? json?.data ?? json;
  return { exit: r.status, data, raw: `${r.stdout}${r.stderr}` };
}
async function waitHybrid(ctlBin, label, ms = 300_000) {
  const t0 = now();
  let r = null;
  for (const deadline = t0 + ms; ; await sleep(1000)) {
    r = recall(ctlBin, QUERY);
    const warnings = r.data?.warnings || [];
    if (r.exit === 0 && r.data?.mode === 'hybrid' && !warnings.includes('semantic_unavailable')) {
      console.log(`    ${label}: recall mode=${r.data.mode} warnings=${JSON.stringify(warnings)} fingerprint=${r.data.model_fingerprint} after ${now() - t0}ms`);
      return { ms: now() - t0, mode: r.data.mode, warnings, fingerprint: r.data.model_fingerprint, items: (r.data.items || []).length };
    }
    if (now() > deadline) throw new CheckFailed(`${label}: recall never hybrid: exit ${r.exit} ${r.raw.slice(0, 600)}`);
  }
}
const QUERY = 'How do we roll back a failed bridge update?';
const installedWorkers = () => Object.fromEntries(WORKERS.map((n) => [n, digest(path.join(P.data, 'bin', n))]));
const bundleWorkers = (dir) => Object.fromEntries(WORKERS.map((n) => [n, digest(path.join(dir, n))]));
const sameWorkers = (a, b) => WORKERS.every((n) => a[n] === b[n]);

// Pack a bundle dir as the release tarball layout the hub offers (bin/<files>).
function packBundle(dir, name) {
  const work = path.join(ROOT, name);
  fs.rmSync(work, { recursive: true, force: true });
  fs.cpSync(dir, path.join(work, 'pkg', 'bin'), { recursive: true, dereference: true });
  const tarball = path.join(work, `${name}.tar.gz`);
  const tar = spawnSync('tar', ['-czf', tarball, '-C', path.join(work, 'pkg'), 'bin'], { encoding: 'utf8' });
  if (tar.status !== 0) throw new Error(`tar ${tar.stderr}`);
  return { tarball, sha256: digest(tarball) };
}
async function hubUpdate(hub, acct, id, bundleDir, version, { allowDowngrade = false } = {}) {
  const row = await bridgeRow(acct, id);
  const { tarball, sha256 } = packBundle(bundleDir, `bundle-${version}`);
  fs.writeFileSync(path.join(hub.dir, 'update-manifest.json'), JSON.stringify({ version, commit_sha: '', targets: { [row.target]: { tarball_url: tarball, sha256 } } }));
  const before = runtimeStatus().pid;
  const t0 = now();
  const res = await http(acct, 'POST', `/api/v1/bridges/${id}/update`, { body: { target_version: version, force: true, drain_timeout_seconds: 30, ...(allowDowngrade ? { allow_downgrade: true } : {}) } });
  expect(res.status === 202, `hub dispatched the update to ${version} (HTTP ${res.status}) ${res.status === 202 ? '' : res.raw}`);
  const { row: after } = await waitNewProcess(acct, id, before, `update to ${version}`);
  return { ms: now() - t0, from_pid: before, to_pid: runtimeStatus().pid, reported_version: after.version };
}

async function restartService(hub, acct, id, label) {
  const before = runtimeStatus().pid;
  const r = spawnSync(path.join(A, 'ham-bridge'), ['service', 'restart', ...hubProfileArgs(hub), '--json'], { env: ENV, encoding: 'utf8', timeout: 60_000 });
  expect(r.status === 0, `${label}: service restart ${r.status === 0 ? '' : r.stdout + r.stderr}`);
  await waitNewProcess(acct, id, before, label);
}

async function main() {
  for (const v of ['HEIMDALL_E2E_HUB_BIN', 'HEIMDALL_E2E_BUNDLE_A', 'HEIMDALL_E2E_BUNDLE_B']) if (!process.env[v]) throw new Error(`set ${v}`);
  const versionOf = (dir) => (/ham-bridge (\S+)/.exec(spawnSync(path.join(dir, 'ham-bridge'), ['--version'], { encoding: 'utf8' }).stdout) || [])[1];
  const vA = versionOf(A);
  const vB = versionOf(B);
  report.bundles = { a: { dir: A, version: vA, workers: bundleWorkers(A) }, b: { dir: B, version: vB, workers: bundleWorkers(B) } };
  console.log(`bundle A ${vA}, bundle B ${vB}`);
  const hub = await startHub();
  P = profileLayout(hub, PROFILE_NAME);
  console.log(`throwaway hub ${hub.base}; service ${P.service}; temp root ${ROOT}`);
  const acct = await account(hub, 'e2e-semantic');
  const S = {};

  await step('1 enroll and install the profile service from bundle A', async () => {
    S.id = await enroll(hub, acct, path.join(A, 'ham-bridge'));
    const setup = spawnSync(path.join(A, 'ham-bridge'), ['setup', ...hubProfileArgs(hub), '--headless', '--no-tray', '--json-progress'], { env: ENV, encoding: 'utf8', timeout: 180_000 });
    expect(setup.status === 0, `ham-bridge setup exits 0 (exit ${setup.status})${setup.status === 0 ? '' : '\n' + setup.stdout + setup.stderr}`);
    for (const deadline = now() + 60_000; !isOnline(await bridgeRow(acct, S.id)); await sleep(500)) {
      if (now() > deadline) throw new CheckFailed('the installed service never connected');
    }
    expect(sameWorkers(installedWorkers(), report.bundles.a.workers), 'setup installed bundle A\'s embedding workers');
    const off = await http(acct, 'GET', embeddingPath(S.id));
    expect(off.status === 200 && off.data?.state === 'off', `semantic search starts Off (${off.status} ${off.data?.state})`);
    report.steps.install = { bridge_id: S.id, version: (await bridgeRow(acct, S.id)).version, idle_rss_mb: mb(procs().filter((p) => p.pid === runtimeStatus().pid).reduce((n, p) => n + p.rss, 0)), service_cgroup_peak_mb: mb(cgroupPeak()) };
  });

  await step('1b seed an agent token and a sealed corpus; recall is lexical while Off', async () => {
    S.store = seedAgentToken();
    await restartService(hub, acct, S.id, 'load the token store');
    const t0 = now();
    await seedChains(acct, SEED_CHAINS);
    report.steps.seed = { chains: SEED_CHAINS, create_ms: now() - t0 };
    if (!SEED_CHAINS) return;
    let r = null;
    for (const deadline = now() + 180_000; ; await sleep(1000)) {
      r = recall(path.join(A, 'ham-ctl'), QUERY);
      const warnings = r.data?.warnings || [];
      if (r.exit === 0 && (r.data?.items || []).length > 0 && !warnings.includes('index_warming')) break;
      if (now() > deadline) throw new CheckFailed(`the seeded chains never reached lexical recall: ${r.raw.slice(0, 600)}`);
    }
    report.steps.seed.indexed_ms = now() - t0;
    report.steps.seed.lexical = { mode: r.data.mode, warnings: r.data.warnings, items: r.data.items.length, top: r.data.items[0]?.source };
    expect(r.data.mode === 'lexical' && r.data.warnings.includes('semantic_unavailable'), `while Off recall is lexical with semantic_unavailable (${r.data.mode} ${JSON.stringify(r.data.warnings)})`);
  });

  await step('2 Settings switch On reaches Ready', async () => {
    const sampler = startSampler();
    try {
      const put = await http(acct, 'PUT', embeddingPath(S.id), { body: { tier: SEMANTIC_ON_TIER, model: '', idle_only: false } });
      expect(put.status === 200 && put.data?.config?.tier === SEMANTIC_ON_TIER, `the bridge saved tier ${SEMANTIC_ON_TIER} (${put.status} ${put.status === 200 ? '' : put.raw})`);
      const ready = await waitReady(acct, S.id, 'enable');
      const s = sampler.stop();
      report.steps.enable = { time_to_ready_ms: ready.ms, timeline: ready.timeline, model: ready.reply.config?.model, fingerprint: ready.reply.fingerprint,
        vectors: { built: ready.reply.vectors_built, total: ready.reply.vectors_total }, download_total: ready.reply.download_total, worker: ready.reply.worker,
        peak_mb: peaks(s), worker_processes: [...s.workers.values()], samples: s.samples };
      expect(true, `Ready after ${ready.ms} ms; vectors ${ready.reply.vectors_built}/${ready.reply.vectors_total}; peaks ${JSON.stringify(report.steps.enable.peak_mb)}`);
    } finally { sampler.stop(); }
  });

  await step('3 ham-ctl recall reports hybrid without semantic_unavailable', async () => {
    const sampler = startSampler();
    const hybrid = await waitHybrid(path.join(A, 'ham-ctl'), 'recall A');
    const s = sampler.stop();
    report.steps.recall_a = { ...hybrid, peak_mb: peaks(s), worker_processes: [...s.workers.entries()] };
    S.workerPidsA = [...s.workers.keys()];
    expect(S.workerPidsA.length > 0, `an embedding worker child of the Bridge served the query (${S.workerPidsA})`);
  });

  await step('4 hub update to bundle B replaces the worker; recall stays hybrid', async () => {
    // Worker builds are reproducible and version-independent, so A and B can carry
    // identical bytes: mark the installed copies stale so the update must rewrite them.
    // A running executable cannot be opened for writing (ETXTBSY): replace by rename.
    for (const n of WORKERS) {
      const f = path.join(P.data, 'bin', n);
      fs.writeFileSync(`${f}.stale`, Buffer.concat([fs.readFileSync(f), Buffer.from('stale semantic e2e worker')]), { mode: 0o755 });
      fs.renameSync(`${f}.stale`, f);
    }
    S.inodesBefore = Object.fromEntries(WORKERS.map((n) => [n, fs.statSync(path.join(P.data, 'bin', n)).ino]));
    const u = await hubUpdate(hub, acct, S.id, B, vB);
    expect(u.reported_version === vB, `the hub reports ${vB} (${u.reported_version})`);
    expect(sameWorkers(installedWorkers(), report.bundles.b.workers), 'the installed embedding workers are bundle B\'s bytes (stale marker gone)');
    expect(WORKERS.every((n) => fs.statSync(path.join(P.data, 'bin', n)).ino !== S.inodesBefore[n]), 'every worker file was replaced (new inode), not edited in place');
    const sampler = startSampler();
    const ready = await waitReady(acct, S.id, 'after update');
    const hybrid = await waitHybrid(path.join(B, 'ham-ctl'), 'recall B');
    const s = sampler.stop();
    const pids = [...s.workers.keys()];
    const bridgePid = runtimeStatus().pid;
    expect(pids.length > 0 && pids.every((p) => !S.workerPidsA.includes(p)) && [...s.workers.values()].every((w) => w.ppid === bridgePid),
      `a new worker process, child of the updated Bridge ${bridgePid}, serves recall (${pids} vs ${S.workerPidsA})`);
    const exes = [...s.workers.values()].map((w) => w.argv0);
    report.steps.update = { ...u, ready_after_update_ms: ready.ms, ...hybrid, worker_pids: pids, worker_argv0: exes, peak_mb: peaks(s) };
  });

  await step('5 hub rollback to bundle A restores A\'s worker; recall stays hybrid', async () => {
    const u = await hubUpdate(hub, acct, S.id, A, vA, { allowDowngrade: true });
    expect(u.reported_version === vA, `the hub reports ${vA} (${u.reported_version})`);
    expect(sameWorkers(installedWorkers(), report.bundles.a.workers), 'the installed embedding workers are bundle A\'s bytes again');
    const ready = await waitReady(acct, S.id, 'after rollback');
    const hybrid = await waitHybrid(path.join(A, 'ham-ctl'), 'recall rollback');
    report.steps.rollback = { ...u, ready_after_rollback_ms: ready.ms, ...hybrid };
  });

  await step('6 uninstall --purge', async () => {
    const un = spawnSync(path.join(A, 'ham-bridge'), ['uninstall', '--service', P.service, '--purge', '--yes', '--headless', '--json-progress'], { env: ENV, encoding: 'utf8', timeout: 120_000 });
    expect(un.status === 0, `uninstall --purge exits 0${un.status === 0 ? '' : '\n' + un.stdout + un.stderr}`);
    expect(!fs.existsSync(P.data) && !fs.existsSync(P.dir), 'no profile files remain');
  });
}

try {
  await main();
} catch (err) {
  results.push(['setup', 'FAIL']);
  console.log(`FAIL setup: ${err?.stack || err}`);
} finally {
  if (P && results.some(([, r]) => r === 'FAIL')) {
    try { console.log(`--- hub.log tail\n${fs.readFileSync(path.join(ROOT, 'hub', 'hub.log'), 'utf8').slice(-3000)}`); } catch { /* none */ }
    spawnSync(path.join(A, 'ham-bridge'), ['uninstall', '--service', P.service, '--purge', '--yes', '--headless'], { env: ENV, timeout: 60_000 });
  }
  for (const c of children) { try { c.kill(); } catch { /* gone */ } }
  await sleep(500);
  try { fs.rmSync(ROOT, { recursive: true, force: true }); } catch { /* busy */ }
}
report.results = results;
if (process.env.HEIMDALL_E2E_REPORT) fs.writeFileSync(process.env.HEIMDALL_E2E_REPORT, JSON.stringify(report, null, 1));
console.log('\n== summary');
for (const [name, r] of results) console.log(`${r} ${name}`);
const failed = results.filter(([, r]) => r === 'FAIL').length;
console.log(failed ? `${failed} step(s) FAILED` : 'all steps PASSED');
process.exitCode = failed ? 1 : 0;
