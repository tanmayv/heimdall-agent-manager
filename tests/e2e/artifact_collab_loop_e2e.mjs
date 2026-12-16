// Live end-to-end check of the collaborative artifact loop (docs/plans/
// artifact-versioning-annotations.md §6) across Hub, Bridge, ham-ctl, vault and
// the UI's own wire/vault modules, on a private throwaway hub + bridge:
//
//   agent:  ham-ctl artifact create (html-bundle v1) -> patch v1->v2
//   user:   one batched review (UI threadToWire + UI vault sealing): text,
//           image_bbox and html_node pins, each @mentioning the agent
//   bridge: exactly ONE coalesced notify_artifact_mention wake reaches the agent
//   agent:  comments --with-context (decrypted bodies + excerpts) -> patch v2->v3
//           (replace_id_outer) -> reply + resolve --addressed-in-version 3
//   checks: @v1 pinned reads (ham-ctl artifact://id@v1 and REST ?version=1) still
//           return v1; the UI diff of v1 -> v3 shows exactly the two edits; the UI
//           opens ham-ctl-sealed change summaries and its own sealed quotes.
//
// Run from the checkout root (needs node_modules for esbuild):
//   HEIMDALL_E2E_BIN_DIR=<dir with ham-hub ham-bridge ham-ctl ham-dev-proxy> \
//   HEIMDALL_E2E_PTY_HOST=<ham-pty-host> HEIMDALL_E2E_NATS_BIN=<nats-server> \
//   node --import ./tests/helpers/vaultEndpointHarness.ts tests/e2e/artifact_collab_loop_e2e.mjs
//
// Binaries must be built with -define:HAM_KEYSTORE_FILE=true (as scripts/local-dev.sh
// does): the bridge then keeps its vault key in files under the temp state root.
// Nothing touches the caller's own hub, bridge or HOME: HEIMDALL_* is scrubbed and
// HOME, XDG_* and HEIMDALL_LOCAL_STATE_ROOT point into a fresh temp root under
// ~/.cache (removed afterwards; HEIMDALL_E2E_KEEP=1 keeps it for debugging). Give
// HEIMDALL_E2E_PTY_HOST a copy dedicated to tests: teardown stops the pty-host
// daemons of that path that this run started.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { promisify } from 'node:util';
import { scrubHeimdallEnv } from './realHomeGuard.mjs';
import { freePort, hubLogin, sessionHeaders } from './hubOidc.mjs';

const exec = promisify(execFile);
const need = (name) => {
  const v = process.env[name];
  if (!v) throw new Error(`${name} is required (see the header of this file)`);
  return path.resolve(v);
};
const bin = need('HEIMDALL_E2E_BIN_DIR');
const ptyHost = need('HEIMDALL_E2E_PTY_HOST');
need('HEIMDALL_E2E_NATS_BIN');
scrubHeimdallEnv();

// A short root: the bridge's pty-host socket path must stay under 104 bytes.
const root = await fs.mkdtemp(path.join(os.homedir(), '.cache', 'hl-art-'));
const local = path.join(root, 'l');
const home = path.join(root, 'home');
await fs.mkdir(home);
const NAME = 'artloop';
const ports = await Promise.all(Array.from({ length: 6 }, () => freePort()));
const [hubPort, proxyPort, uiPort, oidcPort, bridgePort, agentPort] = ports.map(String);
const uiOrigin = `http://127.0.0.1:${uiPort}`;
const api = `http://127.0.0.1:${proxyPort}`;
const env = {
  ...process.env, HOME: home, XDG_CONFIG_HOME: path.join(home, '.config'), XDG_STATE_HOME: path.join(home, '.local/state'),
  XDG_DATA_HOME: path.join(home, '.local/share'), XDG_CACHE_HOME: path.join(home, '.cache'),
  HEIMDALL_LOCAL_STATE_ROOT: local, HEIMDALL_LOCAL_KEYSTORE: 'file', HEIMDALL_LOCAL_UI_ORIGIN: uiOrigin,
  PATH: `${root}:${process.env.PATH}`,
};
// The UI vault modules (approver, sealing) read the UI origin from this process.
process.env.HEIMDALL_LOCAL_UI_ORIGIN = uiOrigin;

const launch = (kind, verb, args = []) => exec('bash', [`scripts/local-${kind}.sh`, verb, '--name', NAME, ...args], { env, timeout: 240000, maxBuffer: 1 << 24 });
const db = path.join(local, 'hubs', NAME, 'hub.db');
const sql = async (query, args = []) => JSON.parse((await exec('python3', ['-c',
  'import sqlite3,json,sys; c=sqlite3.connect(sys.argv[1]); r=c.execute(sys.argv[2],json.loads(sys.argv[3])); print(json.dumps(r.fetchall())); c.commit()',
  db, query, JSON.stringify(args)])).stdout);
const waitFor = async (predicate, label, ms = 30000) => {
  for (const deadline = Date.now() + ms; Date.now() < deadline;) {
    const result = await predicate();
    if (result) return result;
    await delay(150);
  }
  throw new Error(`Timed out waiting for ${label}`);
};
const pass = (msg) => console.log(`PASS ${msg}`);

let session = '';
const rest = async (route, method = 'GET', body, { raw = false } = {}) => {
  if (!session) session = await hubLogin(api, '');
  const response = await fetch(`${api}/api/v1${route}`, {
    method, body: body === undefined ? undefined : JSON.stringify(body), signal: AbortSignal.timeout(35000),
    headers: sessionHeaders(session, uiOrigin, body === undefined ? {} : { 'Content-Type': 'application/json' }),
  });
  if (raw) return response;
  const text = await response.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* not JSON */ }
  assert.ok(response.ok, `${method} ${route}: ${response.status} ${text.slice(0, 400)}`);
  return json?.data ?? json;
};

let instance;
let ctlSeq = 0;
const agentBase = () => path.join(root, instance.agent_instance_id);
const wakeLog = () => `${agentBase()}.stdin.log`;
// ham-ctl runs as a child of the stub agent (see the stub): spool argv, await result.
const ctl = async (args, { allowFail = false } = {}) => {
  const stem = path.join(`${agentBase()}.spool`, String(++ctlSeq).padStart(4, '0'));
  await fs.writeFile(`${stem}.req.new`, JSON.stringify(args));
  await fs.rename(`${stem}.req.new`, `${stem}.req`);
  const result = await waitFor(async () => fs.readFile(`${stem}.out`, 'utf8').then(JSON.parse, () => false), `ham-ctl ${args.join(' ')}`, 90000);
  if (result.code === 0) return result.stdout;
  if (allowFail) return { failed: true, code: result.code, stdout: result.stdout, stderr: result.stderr };
  throw new Error(`ham-ctl ${args.join(' ')} failed (${result.code}): ${result.stdout}\n${result.stderr}`);
};
const ctlJson = async (args) => JSON.parse(await ctl(args));

// ---- v1 page and the review it gets -------------------------------------------------
const V1_HTML = [
  '<!doctype html>',
  '<html><head><meta charset="utf-8"><title>Launch plan</title></head><body>',
  '<section id="hero"><h1>Launch plan</h1>',
  '<p>We ship the beta to ten design partners in March.</p></section>',
  '<section id="pricing"><h2>Pricing</h2>',
  '<p>Starter costs 10 dollars per seat.</p></section>',
  '<section id="faq"><h2>FAQ</h2><p>Refunds within 30 days.</p></section>',
  '</body></html>',
  '',
].join('\n');
const QUOTE = 'Refunds within 30 days.';
const ptyHostsBefore = new Set((await exec('pgrep', ['-f', `${ptyHost} daemon`]).catch(() => ({ stdout: '' }))).stdout.split('\n').filter(Boolean).map(Number));

try {
  // ---- private hub + bridge with a stub provider -----------------------------------
  await launch('hub', 'start', ['--hub-port', hubPort, '--proxy-port', proxyPort, '--ui-port', uiPort, '--oidc-port', oidcPort,
    '--no-ui', '--no-plan-limits', '--build', 'none', '--bin-dir', bin]);
  console.log('fixture hub ready at', api);
  // The stub stands in for the provider CLI (an "agent"): it reports start-success,
  // logs every line typed into its terminal (wake notices arrive there), and runs
  // the ham-ctl commands this script spools for it. ham-ctl must run INSIDE the
  // agent's process tree: on Linux/macOS the bridge identifies the caller by
  // process (caller_identity.odin), exactly as for a real agent. The hub's catalog
  // is left untouched (the bridge pins launch recipes to its compiled registry and
  // refuses an edited one): the stub is the `codex` binary on PATH.
  const provider = path.join(root, 'codex');
  await fs.writeFile(provider, '#!/usr/bin/env python3\n'
    + 'import json, os, sys, subprocess, threading, time\n'
    + 'if "--version" in sys.argv: print("codex-cli 0.162.0"); sys.exit()\n'
    + 'if "plugin" in sys.argv: print(\'{"installed":[],"available":[]}\'); sys.exit()\n'
    + 'if not os.environ.get("HEIMDALL_AGENT_INSTANCE_ID"): sys.exit(2)\n'
    + `ctl = ${JSON.stringify(path.join(bin, 'ham-ctl'))}\n`
    + `base = os.path.join(${JSON.stringify(root)}, os.environ["HEIMDALL_AGENT_INSTANCE_ID"])\n`
    + 'spool = base + ".spool"; os.makedirs(spool, exist_ok=True)\n'
    + 'subprocess.run([ctl, "start-success"], check=True)\n'
    + 'def stdin_log():\n'
    + '  with open(base+".stdin.log", "a", buffering=1) as log:\n'
    + '    for line in sys.stdin: log.write(line)\n'
    + 'threading.Thread(target=stdin_log, daemon=True).start()\n'
    + 'open(base+".ready", "w").close()\n'
    + 'while True:\n'
    + '  for name in sorted(os.listdir(spool)):\n'
    + '    if not name.endswith(".req"): continue\n'
    + '    req = os.path.join(spool, name)\n'
    + '    with open(req) as f: argv = json.load(f)\n'
    + '    os.remove(req)\n'
    + '    p = subprocess.run([ctl] + argv, capture_output=True, text=True, cwd=os.path.dirname(base))\n'
    + '    out = req[:-4] + ".out"\n'
    + '    with open(out+".new", "w") as f: json.dump({"code": p.returncode, "stdout": p.stdout, "stderr": p.stderr}, f)\n'
    + '    os.rename(out+".new", out)\n'
    + '  time.sleep(0.05)\n', { mode: 0o700 });
  await launch('bridge', 'start', ['--hub', NAME, '--port', bridgePort, '--local-endpoint-port', agentPort,
    '--build', 'none', '--bin-dir', bin, '--pty-host-bin', ptyHost, '--auto-enroll']);
  const [bridge] = await rest('/bridges');
  assert.ok(bridge?.bridge_id, 'the bridge enrolled');
  // 503 bridge_busy (provider_catalog_not_ready) until the bridge has its catalog.
  await waitFor(async () => (await rest(`/bridges/${bridge.bridge_id}/providers/discover`, 'POST', {}, { raw: true })).ok, 'provider discovery', 60000);
  await rest(`/bridges/${bridge.bridge_id}/providers/codex`, 'PUT', { enabled: true });
  const [[model]] = await sql("SELECT model_id FROM provider_models WHERE provider='codex' AND state='active' ORDER BY rank LIMIT 1");
  const chain = await rest('/task-chains', 'POST', { title: 'Artifact loop fixture' });
  const coordAgent = await rest('/agents', 'POST', { name: 'Artifact loop coordinator', slug: 'artloop-coord', instructions: 'Synthetic loopback process' });
  await rest('/agent-instances', 'POST', { agent_id: coordAgent.agent_id, bridge_id: bridge.bridge_id, provider: 'codex', model, chain_id: chain.chain_id, display_name: 'Artifact loop coordinator' });
  const agent = await rest('/agents', 'POST', { name: 'Artifact loop worker', slug: 'artloop-worker', instructions: 'Synthetic loopback process' });
  instance = await rest('/agent-instances', 'POST', { agent_id: agent.agent_id, bridge_id: bridge.bridge_id, provider: 'codex', model, chain_id: chain.chain_id, display_name: 'Artifact loop worker' });
  await waitFor(async () => (await rest(`/agent-instances/${instance.agent_instance_id}`)).runtime_status === 'running', 'worker start-success', 60000);
  await waitFor(async () => fs.access(`${agentBase()}.ready`).then(() => true, () => false), 'worker command loop');
  console.log('fixture worker running', instance.agent_instance_id);
  // The bridge receives its keyring (unseal) right after approval; ham-ctl's
  // delegated keyring needs it before the first sealed write.
  const vaultReady = async () => {
    const out = await ctl(['vault', 'status'], { allowFail: true });
    const text = typeof out === 'string' ? out : `${out.stdout}${out.stderr}`;
    return /"current_epoch":[1-9]/.test(text) ? text : (console.log('vault status:', text.trim().slice(0, 300)), false);
  };
  await waitFor(vaultReady, 'bridge vault keyring for ham-ctl', 60000);

  // ---- 1. agent creates v1 (html-bundle) --------------------------------------------
  const site = path.join(root, 'site');
  await fs.mkdir(site);
  await fs.writeFile(path.join(site, 'index.html'), V1_HTML);
  const created = await ctlJson(['artifact', 'create', '--name', 'launch-plan', '--kind', 'html-bundle', '--directory', site]);
  const artifactId = JSON.stringify(created).match(/art_[A-Za-z0-9_]+/)?.[0];
  assert.ok(artifactId, `create printed an artifact id: ${JSON.stringify(created)}`);
  pass(`ham-ctl created html-bundle ${artifactId} v1`);

  // ---- 2. targeted patch v1 -> v2 ----------------------------------------------------
  const ops2 = path.join(root, 'ops-v2.json');
  await fs.writeFile(ops2, JSON.stringify({ ops: [{ op: 'patch_file', path: 'index.html', ops: [{ op: 'replace_text', old: 'ten design partners', new: 'twelve design partners' }] }] }));
  await ctl(['artifact', 'patch', artifactId, '--base-version', '1', '--summary', 'twelve partners', '--ops-file', ops2]);
  const stale = await ctl(['artifact', 'patch', artifactId, '--base-version', '1', '--summary', 'stale', '--replace', 'March', '--with', 'April', '--file', 'index.html'], { allowFail: true });
  assert.ok(stale.failed && stale.code === 3 && /version_conflict/.test(stale.stdout + stale.stderr), `a stale base exits 3 version_conflict: ${JSON.stringify(stale)}`);
  const ambiguous = await ctl(['artifact', 'patch', artifactId, '--base-version', '2', '--summary', 'ambiguous', '--replace', '</p></section>', '--with', 'x', '--file', 'index.html'], { allowFail: true });
  assert.ok(ambiguous.failed, 'a replace_text matching more than once fails closed');
  const versionsAfter2 = await rest(`/artifacts/${artifactId}/versions`);
  assert.equal((Array.isArray(versionsAfter2) ? versionsAfter2 : versionsAfter2.data)[0].version_no, 2, 'the fail-closed patches uploaded nothing');
  pass('patch v1->v2 uploaded; stale base -> exit 3 version_conflict; ambiguous replace fails closed');

  // ---- 3. the user's batched review, sealed by the UI's own code --------------------
  const { openSeedApprover } = await import('../../scripts/local-runtime/approver.mjs');
  const { importKeyring } = await import('../../src/ui/utils/vaultKeyring.ts');
  const { threadToWire, normalizeThread } = await import('../../src/ui/api/endpoints/artifactThreads.ts');
  const { decryptVaultText } = await import('../../src/ui/utils/vaultCrypto.ts');
  const { diffTexts } = await import('../../src/ui/utils/textDiff.ts');
  const ap = await openSeedApprover({ api, key: path.join(local, 'hubs', NAME, 'approver', 'device.json') });
  const keyring = await importKeyring(Uint8Array.from(ap.keyringBytes), ap.userId);
  ap.keyringBytes.fill(0);
  const mention = { kind: 'instance', id: instance.agent_instance_id };
  const drafts = [
    { kind: 'thread', draftId: 'd1', artifactVersion: 2, mentions: [mention], body: '@worker please say "calendar days" here',
      anchor: { kind: 'text', exact: QUOTE, prefix: '<h2>FAQ</h2><p>', suffix: '</p></section>', lineStart: 7, lineEnd: 7 } },
    { kind: 'thread', draftId: 'd2', artifactVersion: 2, mentions: [mention], body: '@worker the logo area is too tight',
      anchor: { kind: 'image_bbox', bbox: { x: 0.1, y: 0.05, w: 0.3, h: 0.2 } } },
    { kind: 'thread', draftId: 'd3', artifactVersion: 2, mentions: [mention], body: '@worker pricing must show the annual plan',
      anchor: { kind: 'html_node', pagePath: 'index.html', selector: '#pricing', textQuote: 'Pricing Starter costs 10 dollars per seat.', viewportWidth: 1280 } },
  ];
  const threads = [];
  for (const d of drafts) threads.push(await threadToWire(d, keyring));
  assert.ok(threads.every((t) => /^vault:v2:/.test(t.body)), 'bodies leave the UI sealed');
  assert.ok(/^vault:v2:/.test(threads[0].anchor.text_quote) && /^vault:v2:/.test(threads[2].anchor.text_quote), 'quotes leave the UI sealed');
  const batch = await rest(`/artifacts/${artifactId}/review-batch`, 'POST', { threads, replies: [] });
  assert.equal(batch.threads.length, 3);
  assert.equal(batch.wakes, 1, 'three pins mentioning one agent => one wake');
  pass(`review batch ${batch.batch_id}: 3 sealed threads, wakes=1`);

  // ---- 4. exactly one coalesced wake reaches the agent ------------------------------
  const wakeLines = async () => (await fs.readFile(wakeLog(), 'utf8').catch(() => '')).split('\n').filter((l) => l.includes('Artifact mention:'));
  const [wake] = await waitFor(async () => { const l = await wakeLines(); return l.length ? l : false; }, 'mention wake in the agent terminal', 30000);
  assert.ok(wake.includes(artifactId) && wake.includes('3 comment threads'), `the wake names the artifact and all three threads: ${wake}`);
  assert.ok(!/vault:v2|calendar|logo|annual/.test(wake), 'the wake carries ids only, no prose');
  await delay(3000);
  assert.equal((await wakeLines()).length, 1, 'still exactly one wake after 3s');
  pass('exactly one coalesced notify_artifact_mention wake reached the agent terminal (ids only)');

  // ---- 5. agent reads the review with context ---------------------------------------
  const review = await ctlJson(['artifact', 'comments', artifactId, '--open-only', '--with-context', '--context-lines', '2']);
  assert.equal(review.open_count, 3);
  const byKind = Object.fromEntries(review.threads.map((t) => [t.anchor_kind, t]));
  assert.equal(byKind.text.comments[0].body, drafts[0].body, 'ham-ctl opens the UI-sealed body');
  assert.equal(byKind.text.anchor.text_quote, QUOTE, 'ham-ctl opens the UI-sealed quote');
  assert.ok(byKind.text.context.anchored && byKind.text.context.excerpt.includes(QUOTE), `text excerpt: ${JSON.stringify(byKind.text.context)}`);
  assert.ok(byKind.html_node.context.anchored && byKind.html_node.context.excerpt.includes('id="pricing"') && !byKind.html_node.context.excerpt.includes('id="faq"'),
    `html_node excerpt is the #pricing element only: ${JSON.stringify(byKind.html_node.context)}`);
  assert.deepEqual(byKind.image_bbox.anchor.bbox, drafts[1].anchor.bbox);
  assert.equal(byKind.image_bbox.context, undefined, 'a bbox needs no excerpt');
  assert.ok(!JSON.stringify(review).includes(V1_HTML.slice(0, 60)), 'only excerpts, never the whole page');
  pass('ham-ctl comments --with-context: decrypted bodies/quotes, text and #pricing excerpts, bbox coords');

  // ---- 6. targeted patch v2 -> v3 by element id, then resolve -----------------------
  const pricing = '<section id="pricing"><h2>Pricing</h2>\n<p>Starter costs 10 dollars per seat, or 100 dollars per year.</p></section>';
  const ops3 = path.join(root, 'ops-v3.json');
  await fs.writeFile(ops3, JSON.stringify({ ops: [{ op: 'patch_file', path: 'index.html', ops: [
    { op: 'replace_id_outer', id: 'pricing', html: pricing },
    { op: 'replace_text', old: QUOTE, new: 'Refunds within 30 calendar days.' },
  ] }] }));
  await ctl(['artifact', 'patch', artifactId, '--base-version', '2', '--summary', 'annual plan + calendar days', '--ops-file', ops3]);
  for (const t of [byKind.text, byKind.html_node]) {
    await ctl(['artifact', 'comment', artifactId, '--thread', t.thread_id, '--body', 'Done in v3.', '--addressed-in-version', '3']);
  }
  const after = await ctlJson(['artifact', 'comments', artifactId]);
  const resolved = after.threads.filter((t) => t.status === 'resolved');
  assert.equal(resolved.length, 2);
  assert.ok(resolved.every((t) => t.resolved_in_version === 3 && t.comments.at(-1).body === 'Done in v3.'));
  assert.equal(after.open_count, 1, 'the bbox thread stays open');
  pass('patch v2->v3 (replace_id_outer + replace_text) and 2 threads resolved in v3 with replies');

  // ---- 7. pinned @v1 reads and the v1 -> v3 diff ------------------------------------
  const v1Pinned = await ctl(['artifact', 'read', `artifact://${artifactId}@v1`, '--file', 'index.html']);
  const v1Flag = await ctl(['artifact', 'read', artifactId, '--version', '1', '--file', 'index.html']);
  const v3 = await ctl(['artifact', 'read', artifactId, '--file', 'index.html']);
  assert.ok(v1Pinned.includes('ten design partners') && v1Pinned.includes(QUOTE) && !v1Pinned.includes('per year'), 'artifact://id@v1 reads v1');
  assert.equal(v1Flag, v1Pinned, '--version 1 and @v1 agree');
  assert.ok(v3.includes('twelve design partners') && v3.includes('per year') && v3.includes('30 calendar days'), 'head is v3');
  const restV1 = await rest(`/artifacts/${artifactId}/content?version=1`, 'GET', undefined, { raw: true });
  assert.equal(restV1.status, 200);
  assert.equal(restV1.headers.get('x-artifact-version'), '1');
  const restV3 = await rest(`/artifacts/${artifactId}/content`, 'GET', undefined, { raw: true });
  assert.equal(restV3.headers.get('x-artifact-version'), '3');
  assert.notEqual(await restV1.text(), await restV3.text(), 'REST ?version=1 serves the v1 payload, not the head');
  const diff = diffTexts(v1Pinned, v3);
  const adds = diff.hunks.flatMap((h) => h.lines).filter((l) => l.kind === 'add').map((l) => l.text);
  const removes = diff.hunks.flatMap((h) => h.lines).filter((l) => l.kind === 'remove').map((l) => l.text);
  assert.ok(removes.some((l) => l.includes('ten design partners')) && adds.some((l) => l.includes('twelve design partners')), JSON.stringify(diff.hunks));
  assert.ok(removes.some((l) => l.includes('10 dollars per seat.')) && adds.some((l) => l.includes('per year')));
  assert.ok(removes.some((l) => l.includes(QUOTE)) && adds.some((l) => l.includes('30 calendar days')));
  assert.equal(adds.length, 3, `exactly the three edited lines changed: ${JSON.stringify(adds)}`);
  pass('@v1 pinned fetch (ham-ctl artifact://id@v1, --version 1, REST ?version=1) and the UI v1->v3 diff');

  // ---- 8. the UI opens what ham-ctl sealed, and its own quotes -----------------------
  const vlist = await rest(`/artifacts/${artifactId}/versions`);
  const rows = Array.isArray(vlist) ? vlist : vlist.data;
  assert.deepEqual(rows.map((r) => r.version_no), [3, 2, 1]);
  assert.ok(/^vault:v2:/.test(rows[0].change_summary), 'the hub stores the summary sealed');
  assert.equal(await decryptVaultText(rows[0].change_summary, keyring), 'annual plan + calendar days', 'the UI opens a ham-ctl-sealed change summary');
  const uiThreads = await rest(`/artifacts/${artifactId}/threads`);
  const opened = await Promise.all(uiThreads.threads.map((t) => normalizeThread(t, keyring)));
  const uiText = opened.find((t) => t.anchor.kind === 'text');
  assert.equal(uiText.anchor.exact, QUOTE);
  assert.equal(uiText.status, 'resolved');
  assert.equal(uiText.comments.at(-1).body, 'Done in v3.', 'the UI opens a ham-ctl-sealed reply');
  assert.ok(opened.every((t) => !t.anchorLocked && t.comments.every((c) => !c.bodyLocked)));
  pass('UI decrypts ham-ctl-sealed change_summary and replies; vault round-trip UI <-> ham-ctl is lossless');

  console.log('ALL PASS artifact collaborative loop');
} finally {
  await launch('bridge', 'stop').catch((e) => console.error('bridge stop:', e.message));
  await launch('hub', 'stop').catch((e) => console.error('hub stop:', e.message));
  // The pty host keeps agent children alive across a bridge stop (by design), so
  // end this run's own: every process naming the temp root (the stub agents), then
  // the pty-host daemons started from this run's binary that did not exist before.
  const pids = async (pattern) => (await exec('pgrep', ['-f', pattern]).catch(() => ({ stdout: '' }))).stdout.split('\n').filter(Boolean).map(Number);
  for (const pid of await pids(root)) { try { process.kill(pid, 'SIGTERM'); } catch { /* gone */ } }
  for (const pid of await pids(`${ptyHost} daemon`)) if (!ptyHostsBefore.has(pid)) { try { process.kill(pid, 'SIGTERM'); } catch { /* gone */ } }
  if (process.env.HEIMDALL_E2E_KEEP) console.log('kept', root);
  else await fs.rm(root, { recursive: true, force: true });
}
