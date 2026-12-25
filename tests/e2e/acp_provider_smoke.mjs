// Opt-in, authenticated ACP smoke for a System (detect-only) provider such as
// copilot or antigravity, against a NAMED local Hub/Bridge; never production.
// Generalises tests/e2e/codex_app_server_smoke.mjs. Its setup doc
// (docs/acp-system-providers-smoke.md) was removed; git history at 0b3302289.
//
// Environment (all required unless a default is shown):
//   ACP_SMOKE_NAME      local-hub.sh / local-bridge.sh instance name (e.g. t3-acp)
//   ACP_SMOKE_PROVIDER  provider id (copilot | antigravity | ...)
//   ACP_SMOKE_MODEL     model to launch with (default: provider default, empty)
//   ACP_SMOKE_API       dev proxy base URL   (default http://127.0.0.1:18980)
//   ACP_SMOKE_HUB       hub base URL for WebSockets (default http://127.0.0.1:18981)
//   ACP_SMOKE_UI        UI origin the hub expects (default http://127.0.0.1:15973)
//   ACP_SMOKE_INSTANCE  ask | yolo (default ask)
//   ACP_SMOKE_WAIT_MS   prompt wait (default 30000)
//   ACP_SMOKE_STATE     local runtime state root (default ~/.local/state/heimdall-local)
//   ACP_SMOKE_EVIDENCE  evidence dir (default .heimdall/acp-smoke-evidence/<provider>)
//
// Modes: setup | status | prompt <text> | resolve <blocker> <decision> | watch [allow|deny] | journal | start | stop
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { hubLogin, sessionHeaders } from './hubOidc.mjs';
import { openSeedApprover } from '../../scripts/local-runtime/approver.mjs';
import { importKeyring } from '../../src/ui/utils/vaultKeyring.ts';
import { encryptVaultText, decryptVaultText } from '../../src/ui/utils/vaultContent.ts';
const require = createRequire(import.meta.url);
const WebSocket = require('ws');

const env = (k, d) => {
  const v = process.env[k];
  if (v !== undefined && v !== '') return v;
  if (d === undefined) throw new Error(k + ' is required');
  return d;
};
const name = env('ACP_SMOKE_NAME');
const provider = env('ACP_SMOKE_PROVIDER');
const model = env('ACP_SMOKE_MODEL', '');
const base = env('ACP_SMOKE_API', 'http://127.0.0.1:18980');
const hubBase = env('ACP_SMOKE_HUB', 'http://127.0.0.1:18981');
const uiOrigin = env('ACP_SMOKE_UI', 'http://127.0.0.1:15973');
for (const u of [base, hubBase]) {
  if (!['127.0.0.1', 'localhost'].includes(new URL(u).hostname)) throw new Error('Local isolated hub required');
}
const stateDir = env('ACP_SMOKE_STATE', path.join(process.env.HOME, '.local/state/heimdall-local'));
const root = path.resolve(env('ACP_SMOKE_EVIDENCE', path.join('.heimdall/acp-smoke-evidence', provider)));
fs.mkdirSync(root, { recursive: true, mode: 0o700 });
const stateFile = path.join(root, 'state.json');
const state = fs.existsSync(stateFile) ? JSON.parse(fs.readFileSync(stateFile, 'utf8')) : {};

const [mode = 'status', ...args] = process.argv.slice(2);
const selection = env('ACP_SMOKE_INSTANCE', 'ask');
if (!['yolo', 'ask'].includes(selection)) throw new Error('ACP_SMOKE_INSTANCE must be yolo or ask');
if (!['setup', 'status', 'prompt', 'resolve', 'watch', 'journal', 'start', 'stop'].includes(mode)) throw new Error('Unknown smoke mode: ' + mode);

const cookie = await hubLogin(base, 'tanmay');
const headers = { ...sessionHeaders(cookie, uiOrigin), 'Content-Type': 'application/json' };
const approver = await openSeedApprover({ api: base, key: path.join(stateDir, 'hubs', name, 'approver/device.json'), user: 'tanmay' });
const keyring = await importKeyring(approver.keyringBytes);
approver.keyringBytes.fill(0);

async function api(method, route, body) {
  const r = await fetch(base + '/api/v1' + route, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });
  const text = await r.text();
  if (!r.ok) throw new Error(method + ' ' + route + ' ' + r.status + ': ' + text);
  return JSON.parse(text).data;
}
async function open(value) {
  if (typeof value === 'string' && value.startsWith('vault:v2:')) return decryptVaultText(value, keyring);
  if (Array.isArray(value)) return Promise.all(value.map(open));
  if (value && typeof value === 'object') return Object.fromEntries(await Promise.all(Object.entries(value).map(async ([k, v]) => [k, await open(v)])));
  return value;
}
function record(file, value) {
  fs.writeFileSync(path.join(root, file + '.json'), JSON.stringify(value, null, 2) + '\n', { mode: 0o600 });
  return value;
}
const delay = (ms) => new Promise((r) => setTimeout(r, ms));
const instance = () => {
  if (!state[selection]) throw new Error('Run setup first');
  return state[selection];
};
const route = () => '/agent-instances/' + instance();

async function status() {
  const inst = await api('GET', route());
  const chat = await api('GET', '/chats/by-instance/' + instance());
  const messages = await open(await api('GET', '/chats/' + chat.conversation_id + '/messages?limit=100'));
  const blockers = await open(await api('GET', route() + '/blockers'));
  record(instance() + '-transcript', messages);
  const summary = {
    instance: inst.agent_instance_id, provider: inst.provider, runtime_status: inst.runtime_status,
    activity_status: inst.activity_status, runtime_transport: inst.runtime_transport, model: inst.model,
    launch_epoch: inst.launch_epoch, last_error: inst.last_error, blockers,
    messages: messages.slice(0, 8).map((m) => ({ message_id: m.message_id, direction: m.direction, body: m.body, message_status: m.message_status, metadata: m.metadata })),
  };
  record(instance() + '-status', summary);
  console.log(JSON.stringify(summary, null, 2));
  return summary;
}

if (mode === 'setup') {
  const bridges = await api('GET', '/bridges');
  state.bridge = bridges.find((b) => b.label === 'local-' + name)?.bridge_id;
  if (!state.bridge) throw new Error('Expected isolated local-' + name + ' bridge');
  record('state', state);
  await api('POST', '/bridges/' + state.bridge + '/providers/discover', { providers: [provider] });
  await delay(3000);
  record(provider + '-provider-status-before', await api('GET', '/bridges/' + state.bridge + '/provider-status'));
  // System runtimes: install is a probe-only Re-check (no npm, no download).
  console.log('recheck', JSON.stringify(await api('POST', '/bridges/' + state.bridge + '/providers/' + provider + '/acp-adapter', { action: 'install' })));
  await delay(Number(process.env.ACP_SMOKE_RECHECK_MS || 15000));
  record(provider + '-provider-status-after', await api('GET', '/bridges/' + state.bridge + '/provider-status'));
  await api('PUT', '/bridges/' + state.bridge + '/providers/' + provider, { enabled: true, transport: 'acp' });
  // One instance at a time: concurrent admission is a known separate issue.
  for (const permission_mode of [selection]) {
    if (state[permission_mode]) continue;
    // Keep the agent id so a failed instance launch can be retried without a slug conflict.
    const agentKey = permission_mode + '_agent';
    const slug = 'acp-smoke-' + provider + '-' + permission_mode;
    if (!state[agentKey]) {
      const existing = await api('GET', '/agents');
      const list = Array.isArray(existing) ? existing : existing?.agents || [];
      const found = list.find((a) => a.slug === slug);
      if (found) state[agentKey] = found.agent_id;
    }
    if (!state[agentKey]) {
      const agent = await api('POST', '/agents', {
        name: 'ACP smoke ' + provider + ' ' + permission_mode, slug, permission_mode,
        instructions: 'Isolated ACP protocol smoke fixture. Keep replies below 10 words. Do not inspect files or run tools unless the user requests them. Reply READY to startup. Follow the smoke prompts exactly.',
      });
      state[agentKey] = agent.agent_id;
      record('state', state);
    }
    const body = { agent_id: state[agentKey], bridge_id: state.bridge, provider };
    if (model) body.model = model;
    const inst = await api('POST', '/agent-instances', body);
    state[permission_mode] = inst.agent_instance_id;
    record('state', state);
    console.log(permission_mode, inst.agent_instance_id);
  }
} else if (mode === 'prompt') {
  if (!args.length) throw new Error('prompt requires text');
  const chat = await api('GET', '/chats/by-instance/' + instance());
  const ticket = await api('POST', '/me/ws-ticket', {});
  const wsUrl = hubBase.replace(/^http/, 'ws') + '/api/v1/user-ws?ticket=' + encodeURIComponent(ticket.ticket);
  const ws = new WebSocket(wsUrl, { headers: { Origin: uiOrigin } });
  const pending = [];
  ws.on('message', (bytes) => {
    try {
      const v = JSON.parse(bytes);
      pending.push(open(v).then((o) => fs.appendFileSync(path.join(root, instance() + '-events.jsonl'), JSON.stringify({ received_at: new Date().toISOString(), event: o }) + '\n')));
    } catch { /* non-JSON frame */ }
  });
  await new Promise((r, j) => { ws.once('open', r); ws.once('error', j); });
  const sent = await api('POST', '/chats/' + chat.conversation_id + '/messages', { body: await encryptVaultText(args.join(' '), keyring) });
  console.log('sent', sent.message_id);
  await delay(Number(process.env.ACP_SMOKE_WAIT_MS || 30000));
  ws.close();
  await Promise.all(pending);
  await status();
} else if (mode === 'resolve') {
  console.log(JSON.stringify(await api('POST', route() + '/blockers/' + args[0] + '/resolve', { decision: args[1], message: 'smoke ' + args[1] + ' once' })));
} else if (mode === 'journal') {
  const inst = await api('GET', route());
  const p = path.join(stateDir, 'bridges', name, 'data/bridge/acp', instance(), inst.launch_epoch, 'state.json');
  const header = JSON.parse(fs.readFileSync(p, 'utf8'));
  const v = JSON.parse(await decryptVaultText(header.sealed_state, keyring));
  const selected = {
    instance: v.instance, launch_epoch: v.launch_epoch, sessionId: v.sessionId, selected_model: v.selected_model,
    selected_mode: v.selected_mode, last_stdout_seq: v.last_stdout_seq, runtime: JSON.parse(v.runtime_json),
    pending_inbound: (v.pending_inbound || []).map((x) => {
      let options;
      try { options = JSON.parse(x.params_json || '{}').options?.map((o) => ({ optionId: o.optionId, kind: o.kind })); } catch { options = undefined; }
      return { method: x.method, blocker_id: x.blocker_id, options, response: x.response_json || '' };
    }),
    pending_outbound: (v.pending_outbound || []).map((x) => ({ method: x.method })),
  };
  record(instance() + '-journal-summary', selected);
  console.log(JSON.stringify(selected, null, 2));
} else if (mode === 'watch') {
  // Act as a viewer the way the UI does (src/ui/api/toolActivityStream.ts): the
  // bridge forwards blocker snapshots only while a tool-stream lease is held
  // (bridge_blockers_drain_outgoing -> bridge_tool_live_demands), so a bare REST
  // GET of /blockers stays empty when nobody watches the conversation.
  const decision = args[0] || '';
  if (decision && !['allow', 'deny'].includes(decision)) throw new Error('watch decision must be allow or deny');
  const chat = await api('GET', '/chats/by-instance/' + instance());
  const ticket = await api('POST', '/me/ws-ticket', {});
  const ws = new WebSocket(hubBase.replace(/^http/, 'ws') + '/api/v1/tool-activity/stream?ticket=' + encodeURIComponent(ticket.ticket), { headers: { Origin: uiOrigin } });
  ws.on('message', (bytes) => fs.appendFileSync(path.join(root, instance() + '-tool-stream.jsonl'), JSON.stringify({ received_at: new Date().toISOString(), frame: String(bytes).slice(0, 4000) }) + '\n'));
  await new Promise((r, j) => { ws.once('open', r); ws.once('error', j); });
  const subscribe = () => {
    ws.send(JSON.stringify({ type: 'subscribe', version: 2, instance_ids: [instance()], views: [{ conversation_id: chat.conversation_id, instance_ids: [instance()] }] }));
    ws.send(JSON.stringify({ type: 'ping' }));
  };
  subscribe();
  const timer = setInterval(subscribe, 5000);
  const deadline = Date.now() + Number(process.env.ACP_SMOKE_WAIT_MS || 30000);
  let seen = null;
  try {
    while (Date.now() < deadline) {
      await delay(1000);
      const blockers = await open(await api('GET', route() + '/blockers'));
      if (!seen && blockers.blockers?.length) {
        seen = { seen_at: new Date().toISOString(), blockers };
        record(instance() + '-blocker-seen', seen);
        console.log('blocker', JSON.stringify(blockers));
        if (decision) {
          const id = blockers.blockers[0].blocker_id;
          const res = await api('POST', route() + '/blockers/' + id + '/resolve', { decision, message: 'smoke ' + decision + ' once' });
          record(instance() + '-blocker-resolved', { resolved_at: new Date().toISOString(), blocker_id: id, decision, res });
          console.log('resolved', id, decision);
        } else break;
      }
    }
  } finally {
    clearInterval(timer);
    ws.close();
  }
  if (!seen) console.log('no blocker seen while watching');
  await status();
} else if (mode === 'start') {
  console.log(JSON.stringify(await api('POST', route() + '/start', {})));
} else if (mode === 'stop') {
  console.log(JSON.stringify(await api('POST', route() + '/stop', {})));
} else {
  await status();
}
