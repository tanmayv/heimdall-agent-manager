// boundary_access approvals (docs/specs/sandboxed-agents.md §5.12), UI side:
// the card's answers send {decision, scope, sealed_op} and seal the scope (the
// shared browser has no project answer and states its risk);
// the target is decrypted on this device; the project's remembered answers list
// renders decrypted targets and Revoke calls the revoke endpoint.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { JSDOM } from 'jsdom';
import { makeVaultStore, unlockVault } from './helpers/vaultEndpointHarness.ts';
import { decryptVaultCommand, encryptVaultText, getActiveVaultKey } from '../src/ui/utils/vaultCrypto.ts';
import { boundaryAccessChoices, boundaryAccessInput, boundaryAccessOf, normalizeBlocker, BOUNDARY_ACCESS_CHOICES, BOUNDARY_BROWSER_RISK } from '../src/ui/components/extension/blockersModel.ts';
import { sandboxEventLabel, normalizeSandboxEvents } from '../src/ui/api/sandboxEvents.ts';
import { normalizeSandboxAccessDecisions } from '../src/ui/api/endpoints/sandboxAccess.ts';
import { AgentBlockerActions, AgentBlockerBody, BoundaryAccessSummary, boundaryAccessWhy } from '../src/ui/components/attention/AgentBlockerCard.tsx';
import { SandboxAccessDecisions } from '../src/ui/components/projects/SandboxAccessDecisions.tsx';

const KEY = 'ab0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd';

test('boundary_access blockers normalize with their deadline and resource', () => {
  const b = normalizeBlocker({ blocker_id: 'bac_1', kind: 'boundary_access', tool_name: 'host', expires_at: '2026-12-19T10:02:00Z',
    input: { resource: 'host', target_sealed: 'vault:v2:x', target_key: KEY, chain_id: 'c', project_id: 'p' } });
  assert.ok(b);
  assert.equal(b!.kind, 'boundary_access');
  assert.equal(b!.expires_at, '2026-12-19T10:02:00Z');
  assert.deepEqual(boundaryAccessInput(b!.input), { resource: 'host', resourceLabel: 'Network host', targetSealed: 'vault:v2:x' });
  assert.equal(boundaryAccessInput({ resource: 'ssh', target_sealed: 'api.example.com' }).targetSealed, '', 'plaintext target never passes');
  assert.deepEqual(BOUNDARY_ACCESS_CHOICES.map((c) => [c.id, c.decision, c.scope]),
    [['allow_once', 'allow', 'once'], ['allow_chain', 'allow', 'chain'], ['allow_project', 'allow', 'project'], ['deny', 'deny', 'once']]);
});

test('sandbox timeline labels boundary_access by its decision', () => {
  assert.equal(sandboxEventLabel('boundary_access', 'asked').label, 'Access requested');
  assert.equal(sandboxEventLabel('boundary_access', 'revoked').label, 'Access revoked');
  assert.equal(sandboxEventLabel('boundary_access', 'timeout').tone, 'warning');
  assert.equal(sandboxEventLabel('boundary_access', '').label, 'Access request');
  assert.equal(normalizeSandboxEvents([{ id: 1, kind: 'boundary_access', decision: 'asked', ts_ms: 1 }])[0].decision, 'asked');
});

test('remembered decisions normalize; plaintext targets are dropped', () => {
  const rows = normalizeSandboxAccessDecisions({ decisions: [
    { decision_id: 'sad_1', project_id: 'p', chain_id: 'c', scope: 'chain', resource: 'host', target_key: KEY, target_sealed: 'vault:v2:x', decision: 'allow', created_at: 't', revoked_at: '' },
    { decision_id: 'sad_2', project_id: 'p', chain_id: '', scope: 'project', resource: 'service', target_sealed: 'db.internal', decision: 'deny' },
    { project_id: 'p' },
  ] });
  assert.equal(rows.length, 2);
  assert.equal(rows[0].scope, 'chain');
  assert.equal(rows[1].scope, 'project');
  assert.equal(rows[1].targetSealed, '');
  assert.equal(rows[1].decision, 'deny');
});

type Call = { method: string; path: string; body: any };

async function withDom(routes: (call: Call) => { status?: number; data: any } | null, run: (env: { store: any; render: (el: React.ReactElement) => Promise<HTMLElement>; calls: Call[]; settle: () => Promise<void> }) => Promise<void>) {
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/', pretendToBeVisual: true });
  const names = ['window', 'document', 'HTMLElement', 'Node', 'Element', 'navigator', 'IS_REACT_ACT_ENVIRONMENT', 'fetch',
    'requestAnimationFrame', 'cancelAnimationFrame'];
  const previous: any = Object.fromEntries(names.map((n) => [n, Object.getOwnPropertyDescriptor(globalThis, n)]));
  const install = (name: string, value: any) => Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
  install('window', dom.window); install('document', dom.window.document); install('HTMLElement', dom.window.HTMLElement);
  install('Node', dom.window.Node); install('Element', dom.window.Element); install('navigator', dom.window.navigator);
  install('IS_REACT_ACT_ENVIRONMENT', true);
  install('requestAnimationFrame', (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 1));
  install('cancelAnimationFrame', (id: any) => clearTimeout(id));
  const calls: Call[] = [];
  install('fetch', async (input: any, init: any = {}) => {
    const full = new URL(String(input?.url ?? input), 'http://localhost');
    const call: Call = { method: String(init?.method || 'GET').toUpperCase(), path: full.pathname + full.search, body: init?.body ? JSON.parse(String(init.body)) : null };
    calls.push(call);
    const hit = routes(call);
    const status = hit ? hit.status ?? 200 : 404;
    const body = hit ? { data: hit.data } : { error: { code: 'not_found', message: 'not found' } };
    return { ok: status < 300, status, headers: { get: () => 'application/json' }, text: async () => JSON.stringify(body), json: async () => body } as any;
  });
  const store = await makeVaultStore();
  const roots: any[] = [];
  const settle = async () => { for (let i = 0; i < 8; i++) await act(async () => { await new Promise((r) => setTimeout(r, 5)); }); };
  const render = async (el: React.ReactElement) => {
    const host = dom.window.document.createElement('div');
    dom.window.document.body.appendChild(host);
    const root = createRoot(host);
    roots.push(root);
    await act(async () => { root.render(React.createElement(Provider, { store }, el)); });
    await settle();
    return host;
  };
  try {
    await run({ store, render, calls, settle });
  } finally {
    for (const r of roots) await act(async () => r.unmount());
    // Drop RTK Query's unused-data timers so the test process exits promptly.
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    store.dispatch(heimdallApi.util.resetApiState());
    // Let jsdom's pending animation frames (RTK's batched notifications) run
    // while the globals they call are still installed.
    await new Promise((r) => setTimeout(r, 50));
    for (const n of names) {
      if (previous[n]) Object.defineProperty(globalThis, n, previous[n]);
      else delete (globalThis as any)[n];
    }
    // jsdom keeps running a closed-over animation frame that calls the global
    // cancelAnimationFrame; leave a harmless one behind.
    if (!(globalThis as any).cancelAnimationFrame) install('cancelAnimationFrame', (id: any) => clearTimeout(id));
  }
}

const noHide: any = { settle() {}, unsettle() {}, recheckAfter() {}, subscribe: () => () => {}, getSnapshot: () => ({ hidden: new Set() }) };

function boundaryItem(targetSealed: string, resource = 'host'): any {
  return {
    kind: 'agent_blocker', card_id: 'blk:bac_1', provider: 'agent_blocker', reason: 'boundary_access', urgency: 'error', status: 'pending',
    snoozed: false, snooze_until: '', attention_since: '2026-12-19T09:59:00Z', title: 'Sandbox access request', rationale: 'Needs your permission',
    primary_op: null, operations: [], context: { chain_title: '', agent_name: '', project_name: '' },
    details: { blocker_kind: 'boundary_access', tool_name: resource, summary: '', agent_id: '', agent_instance_id: 'inst_1', created_at: '', expires_at: '',
      input: { resource, target_sealed: targetSealed, target_key: KEY, chain_id: 'chn_1', project_id: 'prj_1' } },
    action_refs: { agent_instance_id: 'inst_1', chain_id: 'chn_1', blocker_id: 'bac_1' },
  };
}

const hubRoutes = (call: Call) => {
  if (call.method === 'GET' && call.path === '/api/v1/agent-instances/inst_1') return { data: { agent_instance_id: 'inst_1', bridge_id: 'brg_1' } };
  if (call.method === 'GET' && call.path === '/api/v1/bridges/brg_1/public-key') return { data: { unseal_boot_id: 'abc123' } };
  if (call.method === 'POST' && call.path.startsWith('/api/v1/agent-instances/inst_1/blockers/bac_1/resolve')) {
    return { data: { resolved: true, delivered: true, decision: call.body?.decision, scope: call.body?.scope } };
  }
  return null;
};

test('the card shows the decrypted target and four answers; each sends its scope, sealed too', async () => {
  await withDom(hubRoutes, async ({ store, render, calls, settle }) => {
    await unlockVault(store, '63'.repeat(32));
    const key = getActiveVaultKey();
    const sealed = await encryptVaultText('api.example.com:443', key);
    const item = boundaryItem(sealed);
    const body = await render(React.createElement(AgentBlockerBody, { item }));
    assert.match(body.textContent ?? '', /Sandbox access request/);
    assert.match(body.textContent ?? '', /Network host/);
    assert.equal(body.querySelector('[data-debug-id="attention-boundary-target"]')?.textContent, 'api.example.com:443');
    assert.doesNotMatch(body.textContent ?? '', /vault:v2:/);

    const done: string[] = [];
    const host = await render(React.createElement(AgentBlockerActions, { item, hiddenCards: noHide, onDone: (l: string) => done.push(l) }));
    const buttons = [...host.querySelectorAll('button')];
    assert.deepEqual(buttons.map((b) => b.textContent), ['Allow once', 'Allow for this chain', 'Allow for this project', 'Deny']);

    const expected: Array<[string, string, string]> = [['allow_once', 'allow', 'once'], ['allow_chain', 'allow', 'chain'], ['allow_project', 'allow', 'project'], ['deny', 'deny', 'once']];
    for (const [id, decision, scope] of expected) {
      const button = host.querySelector(`[data-debug-id="attention-blocker-${id}-bac_1"]`) as HTMLButtonElement;
      assert.ok(button, id);
      await act(async () => { button.dispatchEvent(new (globalThis as any).window.MouseEvent('click', { bubbles: true })); });
      await settle();
      const posts = calls.filter((c) => c.method === 'POST');
      const last = posts[posts.length - 1];
      assert.equal(last.path, '/api/v1/agent-instances/inst_1/blockers/bac_1/resolve');
      assert.equal(last.body.decision, decision);
      assert.equal(last.body.scope, scope);
      if (decision === 'deny') {
        // A deny is the fail-safe answer: from the card (keepalive) it goes out unsealed.
        assert.equal(last.body.sealed_op, undefined);
        continue;
      }
      assert.match(String(last.body.sealed_op), /^vault:/, `${id} is sealed`);
      const opened = JSON.parse(await decryptVaultCommand(last.body.sealed_op, key));
      assert.equal(opened.kind, 'permission_decision');
      assert.equal(opened.session_id, 'bac_1');
      assert.equal(opened.bridge_id, 'brg_1');
      // The seal names exactly what the card showed: the bridge refuses an allow
      // whose sealed resource/target differ from the request it raised.
      const named = { resource: 'host', target: 'api.example.com:443' };
      assert.deepEqual(opened.params, { agent_instance_id: 'inst_1', decision, message: '', scope, ...named });
    }
    assert.deepEqual(done, ['Allowed', 'Allowed', 'Allowed', 'Denied']);
  });
});

// The deck loads cards with view=light: no details, only the compact `boundary`
// field. The card must still name the target and seal an Allow for it (M1.8b).
function lightBoundaryItem(targetSealed: string, resource = 'host'): any {
  const { details: _omitted, title: _t, rationale: _r, operations: _o, ...rest } = boundaryItem(targetSealed, resource);
  return { ...rest, details: {}, boundary: { resource, target_sealed: targetSealed } };
}

test('a light-view card names the target, says what is asked, and seals Allow for it', async () => {
  await withDom(hubRoutes, async ({ store, render, calls, settle }) => {
    await unlockVault(store, '63'.repeat(32));
    const key = getActiveVaultKey();
    const item = lightBoundaryItem(await encryptVaultText('github.com:443', key));
    assert.deepEqual(boundaryAccessOf(item), { resource: 'host', resourceLabel: 'Network host', targetSealed: item.boundary.target_sealed });
    const body = await render(React.createElement(BoundaryAccessSummary, { item }));
    assert.equal(body.querySelector('[data-debug-id="attention-boundary-target"]')?.textContent, 'github.com:443');
    assert.match(body.textContent ?? '', /Network host/);
    assert.match(body.querySelector('[data-debug-id="attention-boundary-why"]')?.textContent ?? '', /open a network connection to this address/);
    assert.doesNotMatch(body.textContent ?? '', /\(sealed\)|Outside access/);

    const host = await render(React.createElement(AgentBlockerActions, { item: { ...item, details: { blocker_kind: 'boundary_access' } }, hiddenCards: noHide }));
    const allow = host.querySelector('[data-debug-id="attention-blocker-allow_once-bac_1"]') as HTMLButtonElement;
    await act(async () => { allow.dispatchEvent(new (globalThis as any).window.MouseEvent('click', { bubbles: true })); });
    await settle();
    const last = calls.filter((c) => c.method === 'POST').pop()!;
    const opened = JSON.parse(await decryptVaultCommand(last.body.sealed_op, key));
    assert.equal(opened.params.resource, 'host');
    assert.equal(opened.params.target, 'github.com:443', 'the seal names the light-view target');
  });
  // The full view (details.input) still wins when present.
  assert.equal(boundaryAccessOf({ details: { input: { resource: 'browser', target_sealed: 'vault:v2:a' } }, boundary: { resource: 'host', target_sealed: 'vault:v2:b' } }).resource, 'browser');
  assert.equal(boundaryAccessWhy('browser'), 'A sandboxed agent wants to control the shared browser from its box.');
});

test('the shared browser is never offered for a project and the card states the risk', async () => {
  const RISK = "Grants full control of the shared browser: it can open any page, including local and private addresses, and use the browser's signed-in sessions.";
  assert.equal(BOUNDARY_BROWSER_RISK, RISK);
  assert.deepEqual(boundaryAccessChoices('browser').map((c) => c.id), ['allow_once', 'allow_chain', 'deny']);
  assert.deepEqual(boundaryAccessChoices('host').map((c) => c.id), ['allow_once', 'allow_chain', 'allow_project', 'deny']);
  await withDom(hubRoutes, async ({ store, render, calls, settle }) => {
    await unlockVault(store, '63'.repeat(32));
    const key = getActiveVaultKey();
    const item = boundaryItem(await encryptVaultText('127.0.0.1:9222', key), 'browser');
    const body = await render(React.createElement(AgentBlockerBody, { item }));
    assert.match(body.textContent ?? '', /Shared browser/);
    assert.equal(body.querySelector('[data-debug-id="attention-boundary-risk"]')?.textContent, RISK);

    const host = await render(React.createElement(AgentBlockerActions, { item, hiddenCards: noHide }));
    assert.deepEqual([...host.querySelectorAll('button')].map((b) => b.textContent), ['Allow once', 'Allow for this chain', 'Deny']);
    assert.equal(host.querySelector('[data-debug-id="attention-blocker-allow_project-bac_1"]'), null);
    const chain = host.querySelector('[data-debug-id="attention-blocker-allow_chain-bac_1"]') as HTMLButtonElement;
    await act(async () => { chain.dispatchEvent(new (globalThis as any).window.MouseEvent('click', { bubbles: true })); });
    await settle();
    const last = calls.filter((c) => c.method === 'POST').pop()!;
    assert.equal(last.body.scope, 'chain');
    const opened = JSON.parse(await decryptVaultCommand(last.body.sealed_op, key));
    assert.equal(opened.params.scope, 'chain', 'the scope is sealed for the bridge');

    // A host request shows no browser warning.
    const hostBody = await render(React.createElement(AgentBlockerBody, { item: boundaryItem(await encryptVaultText('api.example.com:443', key)) }));
    assert.equal(hostBody.querySelector('[data-debug-id="attention-boundary-risk"]'), null);
  });
});

test('a locked vault shows (sealed), never ciphertext', async () => {
  await withDom(hubRoutes, async ({ render }) => {
    const body = await render(React.createElement(AgentBlockerBody, { item: boundaryItem('vault:v2:e1:abcdef') }));
    assert.match(body.querySelector('[data-debug-id="attention-boundary-target"]')?.textContent ?? '', /\(sealed\)/);
    assert.doesNotMatch(body.textContent ?? '', /abcdef/);
  });
});

test('the project list shows remembered answers with decrypted targets; Revoke calls the endpoint', async () => {
  let decisions: any[] = [];
  const routes = (call: Call) => {
    if (call.method === 'GET' && call.path.startsWith('/api/v1/sandbox-access/decisions?')) return { data: { decisions } };
    if (call.method === 'POST' && call.path === '/api/v1/sandbox-access/decisions/sad_1/revoke') {
      decisions = decisions.filter((d) => d.decision_id !== 'sad_1');
      return { data: { revoked: true, decision: {}, bridges_notified: 1 } };
    }
    return null;
  };
  await withDom(routes, async ({ store, render, calls, settle }) => {
    await unlockVault(store, '63'.repeat(32));
    const key = getActiveVaultKey();
    decisions = [
      { decision_id: 'sad_1', project_id: 'prj_1', chain_id: 'chn_1', scope: 'chain', resource: 'host', target_key: KEY, target_sealed: await encryptVaultText('api.example.com:443', key), decision: 'allow', created_at: '2026-12-19T10:00:00Z', revoked_at: '' },
      { decision_id: 'sad_2', project_id: 'prj_1', chain_id: '', scope: 'project', resource: 'service', target_key: KEY, target_sealed: await encryptVaultText('postgres', key), decision: 'deny', created_at: '2026-12-19T09:00:00Z', revoked_at: '' },
    ];
    const host = await render(React.createElement(SandboxAccessDecisions, { projectId: 'prj_1' }));
    assert.ok(calls.some((c) => c.method === 'GET' && c.path === '/api/v1/sandbox-access/decisions?project_id=prj_1'), calls.map((c) => c.path).join(','));
    const rows = [...host.querySelectorAll('[data-debug-id="sandbox-access-decision"]')];
    assert.equal(rows.length, 2);
    assert.equal(rows[0].querySelector('[data-debug-id="sandbox-access-target"]')?.textContent, 'api.example.com:443');
    assert.match(rows[0].textContent ?? '', /Network host/);
    assert.match(rows[0].textContent ?? '', /Allowed/);
    assert.match(rows[0].textContent ?? '', /This chain/);
    assert.equal(rows[1].querySelector('[data-debug-id="sandbox-access-target"]')?.textContent, 'postgres');
    assert.match(rows[1].textContent ?? '', /Host service.*Denied.*Whole project/);
    assert.doesNotMatch(host.textContent ?? '', /vault:v2:/);

    const revoke = host.querySelector('[data-debug-id="sandbox-access-revoke-sad_1"]') as HTMLButtonElement;
    await act(async () => { revoke.dispatchEvent(new (globalThis as any).window.MouseEvent('click', { bubbles: true })); });
    await settle();
    assert.ok(calls.some((c) => c.method === 'POST' && c.path === '/api/v1/sandbox-access/decisions/sad_1/revoke'));
    // The list refetches after the revoke and drops the row.
    assert.equal(host.querySelectorAll('[data-debug-id="sandbox-access-decision"]').length, 1);
  });
});
