// Settings > Cloud bridge (C6.2; plan docs/plans/c6-settings-onboarding-increments.md
// §3.2-§3.4, §3.7): the browser Enable ceremony, the Worker answer mapping, the Worker
// origin from the build, the approval carrying target_bridge_id and the enrol nonce,
// the Claude credential sealed in the browser (C3.3's fixture), and the panel's states.
// Hermetic (stubbed fetch, fake approval). The run against a real hub, the real Worker
// code and the image is scripts/remote-bridge/ceremony-e2e.mjs.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_remote_bridge_panel_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '..');
const ceremonyMod = await import('../src/ui/utils/remoteBridgeCeremony.ts');
const { runEnableCeremony, classifyWorkerAnswer, CeremonyError, postWorkerEnrol, ceremonyFailureCopy, CEREMONY_FAILURE_COPY } = ceremonyMod;
const { ApiError } = await import('../src/ui/api/cookieFetch.ts');
const { drawRemoteBridgePairing, remoteBridgeApprovalBody, waitForRemoteGrant } = await import('../src/ui/utils/remoteBridgePairing.ts');
const { parseRemoteWorkerOrigin } = await import('../src/ui/utils/remoteWorkerOrigin.ts');
const { enableRemoteBridge, disableRemoteBridge, normalizeRemoteBridgeStatus } = await import('../src/ui/api/endpoints/remoteBridge.ts');
const { sealProviderCredential, openProviderCredential, providerCredentialAad } = await import('../src/ui/utils/vaultCrypto.ts');
const { importKeyring } = await import('../src/ui/utils/vaultKeyring.ts');
const { saveClaudeCredential, checkClaudeSecret } = await import('../src/ui/utils/remoteBridgeCredential.ts');
const { currentHubOrigin, EMPTY_CREDENTIAL_DRAFT, RemoteBridgePanelView, CLOUD_EXPOSURE_COPY, DISABLE_DELETES, PLAN_COPY, UPGRADE_HREF } = await import('../src/ui/components/settings/RemoteBridgePanel.tsx');
const { SETTINGS_CATEGORIES } = await import('../src/ui/components/settings/SettingsModal.tsx');

const WORKER = 'https://worker.example.test';
const HUB_ORIGIN = 'https://hub.example.test:443';
const hex = (s: string) => Uint8Array.from(Buffer.from(s, 'hex'));
const FIXTURE = JSON.parse(fs.readFileSync(path.join(root, 'tests/fixtures/provider_credential_envelope.json'), 'utf8'));
const VECTORS = JSON.parse(fs.readFileSync(path.join(here, 'fixtures/vault_v2_vectors.json'), 'utf8'));

type Req = { url: string; method: string; headers: Record<string, string>; body: string };

/** A fetch stub that records every request and answers by route. */
function stubFetch(route: (r: Req) => { status: number; body: unknown } | 'network-error') {
  const requests: Req[] = [];
  const previous = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const r: Req = { url: String(input), method: String(init.method || 'GET').toUpperCase(), headers: { ...(init.headers || {}) }, body: typeof init.body === 'string' ? init.body : '' };
    requests.push(r);
    const a = route(r);
    if (a === 'network-error') throw new TypeError('Failed to fetch');
    return new Response(JSON.stringify(a.body), { status: a.status, headers: { 'content-type': 'application/json' } });
  }) as typeof fetch;
  return { requests, restore: () => { globalThis.fetch = previous; } };
}

/** Ceremony deps with a scripted Worker; records hub calls (enable/cancel) and approvals. */
function scripted(workerAnswers: Array<{ status: number | null; body?: unknown }>) {
  const log: string[] = [];
  const approvals: any[] = [];
  let n = 0;
  const deps = {
    workerOrigin: WORKER, hubOrigin: HUB_ORIGIN, label: 'Cloud bridge',
    enable: async () => { n += 1; log.push('enable'); return { ticket: `ticket-${n}`, nonce: `nonce_${n}_abcdefghijklmnop`, attachBridgeId: '' }; },
    cancel: async () => { log.push('cancel'); },
    drawPairing: (o: string) => drawRemoteBridgePairing(o),
    postEnrol: async (_o: string, body: any) => { log.push(`enrol ${body.ticket}`); const a = workerAnswers.shift()!; return { status: a.status, body: a.body ?? null }; },
    approve: async (_p: any, _l: string, target: any) => { log.push('approve'); approvals.push(target); return { bridgeId: 'brg_cloud', deviceId: 'dev_x' }; },
  };
  return { deps, log, approvals };
}

test('409 container_active, 401 invalid_ticket, 400, 500 and a CORS refusal map to their states', async () => {
  // The table (plan §3.2).
  assert.equal(classifyWorkerAnswer(200, { accepted: true }), 'accepted');
  assert.equal(classifyWorkerAnswer(409, { error: 'container_active' }), 'container_active');
  assert.equal(classifyWorkerAnswer(401, { error: 'invalid_ticket' }), 'invalid_ticket');
  assert.equal(classifyWorkerAnswer(409, { error: 'ticket_used' }), 'invalid_ticket');
  assert.equal(classifyWorkerAnswer(400, { error: 'bad_request' }), 'bad_request');
  assert.equal(classifyWorkerAnswer(500, { error: 'internal' }), 'internal');
  assert.equal(classifyWorkerAnswer(502, { error: 'start_failed' }), 'internal');
  assert.equal(classifyWorkerAnswer(403, { error: 'forbidden' }), 'unreachable', 'the Worker refuses an origin outside UI_ORIGINS');
  assert.equal(classifyWorkerAnswer(null, null), 'unreachable', 'a browser reports a CORS refusal as a network error');

  // 409 once: the UI asks the hub again (which destroys) and retries; it succeeds.
  let s = scripted([{ status: 409, body: { error: 'container_active' } }, { status: 200, body: { accepted: true } }]);
  assert.deepEqual(await runEnableCeremony(s.deps), { bridgeId: 'brg_cloud', deviceId: 'dev_x' });
  assert.deepEqual(s.log, ['enable', 'enrol ticket-1', 'enable', 'enrol ticket-2', 'approve']);

  const cases: Array<[string, Array<{ status: number | null; body?: unknown }>, string, string[]]> = [
    ['409 twice', [{ status: 409, body: { error: 'container_active' } }, { status: 409, body: { error: 'container_active' } }], 'busy', ['enable', 'enrol ticket-1', 'enable', 'enrol ticket-2', 'cancel']],
    ['401', [{ status: 401, body: { error: 'invalid_ticket' } }], 'expired', ['enable', 'enrol ticket-1', 'cancel']],
    ['400', [{ status: 400, body: { error: 'bad_request' } }], 'bad_request', ['enable', 'enrol ticket-1', 'cancel']],
    ['500 twice', [{ status: 500, body: { error: 'internal' } }, { status: 500, body: { error: 'internal' } }], 'service_failed', ['enable', 'enrol ticket-1', 'enable', 'enrol ticket-2', 'cancel']],
    ['CORS refusal', [{ status: null }], 'unreachable', ['enable', 'enrol ticket-1', 'cancel']],
    ['403 from the Worker', [{ status: 403, body: { error: 'forbidden' } }], 'unreachable', ['enable', 'enrol ticket-1', 'cancel']],
  ];
  for (const [name, answers, kind, log] of cases) {
    s = scripted(answers);
    await assert.rejects(runEnableCeremony(s.deps), (e: any) => e instanceof CeremonyError && e.kind === kind, name);
    assert.deepEqual(s.log, log, `${name}: a failed ceremony ends on the hub (container destroyed)`);
  }
  // 500 once, then accepted: one automatic retry with a new ticket.
  s = scripted([{ status: 500, body: { error: 'internal' } }, { status: 200, body: { accepted: true } }]);
  await runEnableCeremony(s.deps);
  assert.deepEqual(s.log, ['enable', 'enrol ticket-1', 'enable', 'enrol ticket-2', 'approve']);

  // A real browser fetch that fails CORS throws a TypeError: postWorkerEnrol answers status null.
  const f = stubFetch(() => 'network-error');
  try {
    assert.deepEqual(await postWorkerEnrol(WORKER, { ticket: 't', code: 'c', pair_salt: 's' }), { status: null, body: null });
  } finally { f.restore(); }

  // A hub refusal destroys nothing and is not followed by a cancel (no ticket was minted).
  s = scripted([]);
  s.deps.enable = async () => { s.log.push('enable'); throw Object.assign(new Error('x'), { status: 409, errorCause: 'recovery_required', details: { reason: 'recovery_required' } }); };
  await assert.rejects(runEnableCeremony(s.deps), (e: any) => e.kind === 'hub_refused' && e.reason === 'recovery_required');
  assert.deepEqual(s.log, ['enable']);
});

test('S is never sent to the hub (request log)', async () => {
  // The production endpoints and Worker request, over one recorded fetch.
  let pairingCode = '';
  let salt = '';
  const f = stubFetch((r) => {
    if (r.url.endsWith('/api/v1/remote-bridge/enable')) return { status: 200, body: { data: { ticket: 'tkt.sig', nonce: 'nonce_abcdefghijklmnop', bridge_slot: 'default', attach_bridge_id: 'brg_existing', expires_at: '2026-12-23T00:09:00Z' } } };
    if (r.url === `${WORKER}/v1/enrol`) return { status: 200, body: { accepted: true } };
    if (r.url.endsWith('/api/v1/device/approve')) return { status: 200, body: { data: { hub_observed: { bridge_id: 'brg_existing' } } } };
    if (r.url.endsWith('/api/v1/remote-bridge/disable')) return { status: 200, body: { data: { state: 'disabled' } } };
    return { status: 404, body: {} };
  });
  try {
    const out = await runEnableCeremony({
      workerOrigin: WORKER, hubOrigin: HUB_ORIGIN, label: 'Cloud bridge',
      enable: enableRemoteBridge, cancel: disableRemoteBridge,
      drawPairing: async (o: string) => { const p = await drawRemoteBridgePairing(o); pairingCode = p.code; salt = p.pairSalt; return p; },
      approve: async (p: any, label: string, target: any) => {
        // The approval path sends the lookup, never the code.
        const { cookieMutation } = await import('../src/ui/api/cookieFetch.ts');
        const d = await cookieMutation('/device/approve', 'POST', remoteBridgeApprovalBody(p.keys.lookup, { expected_version: 1, statement: 's', signature: {} }, label, target));
        return { bridgeId: d.hub_observed.bridge_id, deviceId: 'dev_x' };
      },
    });
    assert.equal(out.bridgeId, 'brg_existing');
    assert.match(pairingCode, /^[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{2}$/);
    const worker = f.requests.filter((r) => r.url.startsWith(WORKER));
    const hub = f.requests.filter((r) => !r.url.startsWith(WORKER));
    assert.equal(worker.length, 1);
    assert.deepEqual(JSON.parse(worker[0].body), { ticket: 'tkt.sig', code: pairingCode, pair_salt: salt }, 'S goes to the Worker, in exactly {ticket, code, pair_salt}');
    assert.ok(hub.length >= 2, 'the hub was called (enable, approve)');
    const symbols = pairingCode.replace(/-/g, '');
    for (const r of hub) {
      const wire = `${r.url} ${JSON.stringify(r.headers)} ${r.body}`;
      assert.ok(!wire.includes(pairingCode) && !wire.includes(symbols), `S reached the hub: ${r.method} ${r.url}`);
    }
    const approve = JSON.parse(hub.find((r) => r.url.endsWith('/device/approve'))!.body);
    assert.equal(approve.target_bridge_id, 'brg_existing', 'the approval attaches to the record bridge');
    assert.equal(approve.enrol_nonce, 'nonce_abcdefghijklmnop', 'the approval carries the Enable nonce');
    assert.equal(approve.new_bridge_label, undefined);
  } finally {
    f.restore();
  }
});

test('Worker origin comes from the build', async () => {
  // Vite replaces import.meta.env at build time; esbuild's define does the same here.
  const require = createRequire(path.join(root, 'package.json'));
  const esbuild = require('esbuild');
  const src = fs.readFileSync(path.join(root, 'src/ui/utils/remoteWorkerOrigin.ts'), 'utf8');
  const built = async (env: Record<string, string>) => {
    const out = esbuild.transformSync(src, { loader: 'ts', format: 'esm', define: { 'import.meta.env': JSON.stringify(env) } }).code;
    return (await import(`data:text/javascript,${encodeURIComponent(out)}`)).REMOTE_WORKER_ORIGIN;
  };
  assert.equal(await built({ VITE_REMOTE_WORKER_ORIGIN: 'https://bridges.example.test' }), 'https://bridges.example.test');
  assert.equal(await built({ VITE_REMOTE_WORKER_ORIGIN: 'http://127.0.0.1:18392' }), 'http://127.0.0.1:18392');
  assert.equal(await built({}), '', 'no origin in the build: no Enable');
  assert.equal(await built({ VITE_REMOTE_WORKER_ORIGIN: 'http://evil.example.test' }), '', 'plain http only for loopback');
  assert.equal(parseRemoteWorkerOrigin('https://w.example.test/path'), '');
  assert.equal(parseRemoteWorkerOrigin('https://w.example.test/'), 'https://w.example.test');

  // A hub answer cannot redirect the Worker request: the ceremony posts only to the build's origin.
  const f = stubFetch((r) => {
    if (r.url.endsWith('/api/v1/remote-bridge/enable')) return { status: 200, body: { data: { ticket: 't', nonce: 'nonce_abcdefghijklmnop', attach_bridge_id: '', worker_url: 'https://evil.example.test', worker_origin: 'https://evil.example.test' } } };
    if (r.url.endsWith('/api/v1/remote-bridge/disable')) return { status: 200, body: { data: {} } };
    return { status: 401, body: { error: 'invalid_ticket' } };
  });
  try {
    await assert.rejects(runEnableCeremony({ workerOrigin: WORKER, hubOrigin: HUB_ORIGIN, label: 'x', enable: enableRemoteBridge, cancel: disableRemoteBridge, drawPairing: drawRemoteBridgePairing, approve: async () => { throw new Error('unreached'); } }));
    assert.ok(f.requests.every((r) => !r.url.includes('evil')));
    assert.equal(f.requests.filter((r) => r.url === `${WORKER}/v1/enrol`).length, 1);
  } finally { f.restore(); }
  await assert.rejects(runEnableCeremony({ ...scripted([]).deps, workerOrigin: '' }), (e: any) => e.kind === 'no_worker');
});

test('a cancelled ceremony ends on the hub, and the approval carries target_bridge_id and the nonce', async () => {
  const abort = new AbortController();
  const s = scripted([{ status: 200, body: { accepted: true } }]);
  s.deps.enable = async () => { s.log.push('enable'); return { ticket: 't', nonce: 'nonce_abcdefghijklmnop', attachBridgeId: 'brg_same' }; };
  s.deps.approve = async (_p: any, _l: string, target: any, signal?: AbortSignal) => {
    s.approvals.push(target);
    s.log.push('approve');
    abort.abort();
    signal?.throwIfAborted();
    return { bridgeId: 'x', deviceId: 'y' };
  };
  await assert.rejects(runEnableCeremony({ ...s.deps, signal: abort.signal } as any), (e: any) => e.kind === 'cancelled');
  assert.deepEqual(s.log, ['enable', 'enrol t', 'approve', 'cancel'], 'cancel after the Worker started the container destroys it');
  assert.deepEqual(s.approvals, [{ targetBridgeId: 'brg_same', enrolNonce: 'nonce_abcdefghijklmnop' }]);

  assert.deepEqual(remoteBridgeApprovalBody('ab'.repeat(32), undefined, 'Cloud bridge', {}), { pair_lookup: 'ab'.repeat(32), approve: true, vault_approval: undefined, new_bridge_label: 'Cloud bridge' });
  const attach = remoteBridgeApprovalBody('ab'.repeat(32), undefined, 'Cloud bridge', { targetBridgeId: 'brg_1', enrolNonce: 'n_1234567890abcdef' });
  assert.equal(attach.target_bridge_id, 'brg_1');
  assert.equal(attach.enrol_nonce, 'n_1234567890abcdef');
  assert.equal('new_bridge_label' in attach, false, 'an attach never also names a new label');

  // The grant wait: 404 and 429 mean "not yet", anything else ends it.
  let calls = 0;
  const info = await waitForRemoteGrant(async () => { calls += 1; if (calls < 3) throw Object.assign(new Error('no'), { status: calls === 1 ? 404 : 429 }); return { kind: 'bridge' } as any; }, 'ab', { pollMs: [1] });
  assert.equal(info.kind, 'bridge');
  await assert.rejects(waitForRemoteGrant(async () => { throw Object.assign(new Error('denied'), { status: 403 }); }, 'ab', { pollMs: [1] }), /denied/);
});

test('API key sealed in the browser; the hub stores only the envelope; remove deletes it', async () => {
  const kr = await importKeyring(hex(VECTORS.keyring.hex));
  assert.equal(kr.vaultId, FIXTURE.vault_id);
  // C3.3's fixture: the browser's sealing reproduces the tokens the hub and bridge accept.
  for (const c of FIXTURE.cases) {
    assert.equal(providerCredentialAad(FIXTURE.owner_user_id, FIXTURE.provider, c.kind), c.aad, c.name);
    const sealed = await sealProviderCredential(c.plaintext, FIXTURE.owner_user_id, FIXTURE.provider, c.kind, kr, hex(c.nonce));
    assert.equal(sealed.envelope, c.token, `${c.name}: same token as the fixture`);
    assert.equal(await openProviderCredential(c.token, FIXTURE.owner_user_id, FIXTURE.provider, c.kind, kr), c.plaintext);
  }
  for (const n of FIXTURE.negative) {
    await assert.rejects(openProviderCredential(n.token, n.owner_user_id, n.provider, n.kind, kr), n.name);
  }

  // The save path: the hub receives {provider, kind, aad, envelope}; the plaintext is nowhere on the wire.
  const secret = 'sk-ant-api03-TEST-ONLY-not-a-real-key-0123456789';
  const store = new Map<string, any>();
  const f = stubFetch((r) => {
    if (r.url.endsWith('/api/v1/remote-bridge/provider-credential') && r.method === 'PUT') {
      store.set('claude', JSON.parse(r.body));
      return { status: 200, body: { data: { provider: 'claude', kind: 'api_key', version: 1, updated_at: '2026-12-23T10:00:00Z' } } };
    }
    if (r.url.endsWith('/api/v1/remote-bridge/provider-credential') && r.method === 'DELETE') return { status: 200, body: { data: { deleted: store.delete('claude') } } };
    return { status: 404, body: {} };
  });
  try {
    const saved = await saveClaudeCredential({ secret: `  ${secret}\n`, kind: 'api_key', ownerUserId: FIXTURE.owner_user_id, keyring: kr });
    assert.deepEqual(saved, { kind: 'api_key', updatedAt: '2026-12-23T10:00:00Z' });
    const put = store.get('claude');
    assert.deepEqual(Object.keys(put).sort(), ['aad', 'envelope', 'kind', 'provider']);
    assert.equal(put.aad, `heimdall-provider-credential-v1|${FIXTURE.owner_user_id}|claude|api_key`);
    assert.match(put.envelope, /^vault:v2:01e2f3cd6d9a41bc:e2:[A-Za-z0-9+/=]+$/, 'a sealed v2 token under the current epoch');
    for (const r of f.requests) assert.ok(!`${r.url} ${r.body}`.includes(secret) && !r.body.includes('TEST-ONLY'), 'the plaintext never reaches the hub');
    assert.equal(await openProviderCredential(put.envelope, FIXTURE.owner_user_id, 'claude', 'api_key', kr), secret, 'only the keyring opens it');
    await assert.rejects(openProviderCredential(put.envelope, 'usr_fedcba9876543210', 'claude', 'api_key', kr), 'bound to the owner');
    const { deleteProviderCredential } = await import('../src/ui/api/endpoints/remoteBridge.ts');
    assert.equal(await deleteProviderCredential(), true);
    assert.equal(store.size, 0);
  } finally {
    f.restore();
  }
  assert.throws(() => checkClaudeSecret('sk-ant-oat01-abc', 'api_key'), /setup-token/);
  assert.throws(() => checkClaudeSecret('   ', 'oauth_token'), /Paste/);
});

// ── the panel ────────────────────────────────────────────────────────────────

async function render(props: Record<string, unknown>) {
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.example.test/', pretendToBeVisual: true });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({ window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, Event: dom.window.Event, IS_REACT_ACT_ENVIRONMENT: true })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  const calls: string[] = [];
  const noop = (name: string) => () => { calls.push(name); };
  const base = {
    workerOrigin: WORKER, status: null, loadError: '', ceremony: null, failure: null, confirmDisable: false, busy: '', notice: '',
    draft: { ...EMPTY_CREDENTIAL_DRAFT },
    onEnable: noop('enable'), onCancel: noop('cancel'), onAskDisable: noop('askDisable'), onDisable: noop('disable'),
    onDismissFailure: noop('dismiss'), onDraft: noop('draft'), onSaveCredential: noop('save'), onRemoveCredential: noop('remove'),
  };
  const r = createRoot(dom.window.document.getElementById('root')!);
  await act(async () => r.render(React.createElement(RemoteBridgePanelView as any, { ...base, ...props })));
  const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  return {
    q, calls, text: () => dom.window.document.body.textContent || '', html: () => dom.window.document.body.innerHTML,
    async restore() {
      await act(async () => r.unmount());
      dom.window.close();
      for (const [key, d] of saved) { if (d) Object.defineProperty(globalThis, key, d); else delete (globalThis as any)[key]; }
    },
  };
}

test('a build-pinned hub origin is used in the canonical form pairing binds', () => {
  assert.equal(currentHubOrigin('https://hub-tunnel.example'), 'https://hub-tunnel.example:443');
});

test('the Claude form starts on the subscription token', async () => {
  const v = await render({ status: status({ state: 'sleeping', bridge_id: 'brg_cloud' }) });
  try {
    assert.equal(v.q('settings-remote-bridge-claude-input')?.getAttribute('placeholder'), 'sk-ant-oat…');
    assert.match(v.q('settings-remote-bridge-claude-form')?.textContent || '', /^[^]*token[^]*API key/i);
  } finally { await v.restore(); }
});

const status = (over: Record<string, unknown>) => normalizeRemoteBridgeStatus({ state: 'disabled', worker_configured: true, recovery_ok: true, credential: null, ...over });

test('the panel shows each state, the copy and the disable confirmation; a credential is never on screen', async () => {
  assert.ok(SETTINGS_CATEGORIES.some((c: any) => c.id === 'cloud-bridge' && c.label === 'Cloud bridge'));

  let v = await render({ status: status({}) });
  try {
    assert.equal(v.q('settings-remote-bridge-pill')!.textContent, 'Off');
    assert.equal((v.q('settings-remote-bridge-enable') as HTMLButtonElement).disabled, false);
    for (const line of CLOUD_EXPOSURE_COPY) assert.ok(v.text().includes(line), line);
    assert.equal(v.q('settings-remote-bridge-worker-origin')!.textContent, WORKER);
    assert.equal(v.q('settings-remote-bridge-claude'), null, 'no sign-in form while the bridge is off');
  } finally { await v.restore(); }

  v = await render({ status: status({ recovery_ok: false }) });
  try {
    assert.ok(v.q('settings-remote-bridge-recovery'));
    assert.equal((v.q('settings-remote-bridge-enable') as HTMLButtonElement).disabled, true, 'Enable needs a recovery key (REQ-CLD-13)');
  } finally { await v.restore(); }

  v = await render({ workerOrigin: '', status: status({}) });
  try {
    assert.ok(v.q('settings-remote-bridge-no-worker'));
    assert.equal(v.q('settings-remote-bridge-enable'), null);
  } finally { await v.restore(); }

  v = await render({ status: status({}), ceremony: { step: 'approving', progress: 'Waiting for your cloud bridge to ask for approval (170 s)…' } });
  try {
    assert.equal(v.q('settings-remote-bridge-pill')!.textContent, 'Turning on');
    assert.equal(v.q('settings-remote-bridge-step-ticket')!.dataset.state, 'done');
    assert.equal(v.q('settings-remote-bridge-step-starting')!.dataset.state, 'done');
    assert.equal(v.q('settings-remote-bridge-step-approving')!.dataset.state, 'current');
    v.q('settings-remote-bridge-cancel')!.click();
    assert.deepEqual(v.calls, ['cancel']);
  } finally { await v.restore(); }

  v = await render({ status: status({ state: 'sleeping', bridge_id: 'brg_cloud', label: 'Cloud bridge' }), confirmDisable: true });
  try {
    assert.equal(v.q('settings-remote-bridge-pill')!.textContent, 'On · sleeping');
    const confirm = v.q('settings-remote-bridge-disable-confirm')!;
    for (const d of DISABLE_DELETES) assert.ok(confirm.textContent!.includes(d), d);
    v.q('settings-remote-bridge-disable-confirm-button')!.click();
    assert.deepEqual(v.calls, ['disable']);
    const input = v.q('settings-remote-bridge-claude-input') as HTMLInputElement;
    assert.equal(input.type, 'password', 'the key is typed into a password field');
  } finally { await v.restore(); }

  // Saved: kind and time only. The draft value (cleared on save) is the only place a secret could be.
  v = await render({ status: status({ state: 'connected', bridge_id: 'brg_cloud', credential: { kind: 'api_key', updated_at: '2026-12-23T10:00:00Z' } }) });
  try {
    assert.equal(v.q('settings-remote-bridge-pill')!.textContent, 'Connected');
    assert.ok(v.q('settings-remote-bridge-claude-saved')!.textContent!.includes('API key'));
    assert.equal(v.q('settings-remote-bridge-claude-form'), null);
    assert.ok(!v.html().includes('sk-ant'), 'no credential material in the DOM');
  } finally { await v.restore(); }

  v = await render({ status: status({ state: 'disabled' }), failure: { tone: 'danger', ...ceremonyMod.CEREMONY_FAILURE_COPY.unreachable } });
  try {
    assert.ok(v.q('settings-remote-bridge-failure')!.textContent!.includes('may not allow this site'));
  } finally { await v.restore(); }
});

test('Hobbyist gate: a free account sees an upgrade prompt instead of Turn on; a downgraded one keeps Turn off', async () => {
  // Older hubs send no plan_allowed: the gate is open.
  assert.equal(normalizeRemoteBridgeStatus({ state: 'disabled' }).planAllowed, true);
  assert.equal(normalizeRemoteBridgeStatus({ state: 'disabled', plan_allowed: false }).planAllowed, false);

  let v = await render({ status: status({ plan_allowed: false, recovery_ok: false }) });
  try {
    assert.equal(v.q('settings-remote-bridge-enable'), null, 'no Turn on for a free account');
    const up = v.q('settings-remote-bridge-upgrade') as HTMLAnchorElement;
    assert.ok(up, 'an upgrade link');
    assert.equal(up.tagName, 'A');
    assert.equal(up.getAttribute('href'), UPGRADE_HREF);
    assert.match(up.textContent || '', /Hobbyist/);
    const plan = v.q('settings-remote-bridge-plan')!;
    assert.equal(plan.dataset.state, 'off');
    assert.ok(plan.textContent!.includes(PLAN_COPY.off.title));
    assert.equal(v.q('settings-remote-bridge-recovery'), null, 'the plan comes first, not the recovery key');
    assert.ok(!v.text().includes('Turn it on to run agents'), 'no "turn it on" line');
  } finally { await v.restore(); }

  // Downgraded with a bridge kept: the state stays visible, Upgrade and Turn off are offered.
  v = await render({ status: status({ plan_allowed: false, state: 'sleeping', bridge_id: 'brg_cloud' }) });
  try {
    assert.equal(v.q('settings-remote-bridge-pill')!.textContent, 'On · sleeping');
    assert.equal(v.q('settings-remote-bridge-plan')!.dataset.state, 'on');
    assert.ok(v.q('settings-remote-bridge-plan')!.textContent!.includes(PLAN_COPY.on.body));
    assert.ok(v.q('settings-remote-bridge-upgrade'));
    assert.ok(v.q('settings-remote-bridge-disable'), 'it can still be turned off and deleted');
  } finally { await v.restore(); }

  // Hobbyist: unchanged (Turn on, no plan prompt).
  v = await render({ status: status({ plan_allowed: true }) });
  try {
    assert.equal((v.q('settings-remote-bridge-enable') as HTMLButtonElement).disabled, false);
    assert.equal(v.q('settings-remote-bridge-upgrade'), null);
    assert.equal(v.q('settings-remote-bridge-plan'), null);
  } finally { await v.restore(); }

  // The hub's Enable refusal and the plan-limit message name the plan.
  assert.match(ceremonyMod.hubRefusalCopy('plan_required').title, /Hobbyist/);
  const { planLimitMessage } = await import('../src/ui/utils/planLimit.ts');
  assert.match(planLimitMessage({ limit: 'cloud_bridge_enabled' }), /Hobbyist/);
});

test('an approval failure shows why: the plan limit in words, else a reason code, never hub prose', async () => {
  const warn = console.warn;
  console.warn = () => undefined;
  try {
    const failApproval = async (err: unknown) => {
      const s = scripted([{ status: 200, body: { accepted: true } }]);
      s.deps.approve = async () => { s.log.push('approve'); throw err; };
      let caught: any;
      await runEnableCeremony(s.deps).catch((e) => { caught = e; });
      assert.ok(caught instanceof CeremonyError);
      assert.deepEqual(s.log, ['enable', 'enrol ticket-1', 'approve', 'cancel'], 'a failed approval ends on the hub');
      return caught;
    };

    // The hub's domain.plan_limit_error on /device/approve: 402 plan_limit_reached + details.
    const planErr = new ApiError('Free plan limit reached (max_bridges: 2 allowed, 2 current). Upgrade your plan to continue.', 402, 'plan_limit_reached', undefined, undefined,
      { limit: 'max_bridges', allowed: 2, current: 2, plan_label: 'Free', upgrade_path: '/settings/account' });
    let e = await failApproval(planErr);
    assert.equal(e.kind, 'plan_limit');
    let copy = ceremonyFailureCopy(e);
    assert.equal(copy.title, CEREMONY_FAILURE_COPY.plan_limit.title);
    assert.equal(copy.body, 'Your plan allows 2 bridges. Reuse an existing bridge or upgrade to add another.');

    // Any other hub refusal: its reason code, not its sentence.
    e = await failApproval(new ApiError('pairing lookup is not pending for <script>', 409, 'conflict', undefined, 'pair_lookup_not_pending'));
    assert.equal(e.kind, 'approval_failed');
    assert.equal(e.reason, 'pair_lookup_not_pending');
    copy = ceremonyFailureCopy(e);
    assert.equal(copy.title, 'This device could not approve your cloud bridge');
    assert.match(copy.body, /Reason: pair_lookup_not_pending$/);
    assert.doesNotMatch(copy.body, /script/);

    // A hub error with no usable code: only its status.
    e = await failApproval(new ApiError('Internal <b>oops</b>', 500, 'Internal Server Error'));
    assert.equal(e.reason, 'HTTP 500');

    // This app's own sentence (no HTTP status) is shown as written.
    e = await failApproval(new Error('Your cloud bridge did not ask for approval in time; start again.'));
    assert.match(ceremonyFailureCopy(e).body, /Reason: Your cloud bridge did not ask for approval in time; start again\.$/);

    // Nothing known: the plain copy.
    e = await failApproval(undefined);
    assert.equal(e.reason, '');
    assert.deepEqual(ceremonyFailureCopy(e), CEREMONY_FAILURE_COPY.approval_failed);
  } finally { console.warn = warn; }

  // The panel puts that copy in its failure alert.
  const failure = { tone: 'danger' as const, ...ceremonyFailureCopy(new CeremonyError('approval_failed', 'x', 'pair_lookup_not_pending')) };
  const v = await render({ status: status({}), failure });
  try {
    const alert = v.q('settings-remote-bridge-failure')!;
    assert.match(alert.textContent || '', /could not approve your cloud bridge/);
    assert.match(alert.textContent || '', /Reason: pair_lookup_not_pending/);
    assert.ok(v.q('settings-remote-bridge-enable'), 'Turn on stays available to start again');
  } finally { await v.restore(); }
});
