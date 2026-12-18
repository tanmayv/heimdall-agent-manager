import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { JSDOM } from 'jsdom';
import { makeVaultStore, unlockVault } from './helpers/vaultEndpointHarness.ts';
import { encryptVaultText, getActiveVaultKey } from '../src/ui/utils/vaultCrypto.ts';
import {
  executionModeBadge,
  normalizeLaunchMode,
  normalizeSandboxEvents,
  parseSandboxDetail,
  sandboxEventLabel,
} from '../src/ui/api/sandboxEvents.ts';
import { InstanceExecutionModePill, SandboxTimeline, SandboxTimelineList } from '../src/ui/components/agents/SandboxTimeline.tsx';

test('the badge follows the launch mode; host is always "full machine access"', () => {
  assert.equal(executionModeBadge('host').label, 'Full machine access');
  assert.equal(executionModeBadge('sandbox').label, 'Sandboxed');
  assert.equal(normalizeLaunchMode('sandbox'), 'sandbox');
  assert.equal(normalizeLaunchMode('host'), 'host');
  assert.equal(normalizeLaunchMode('weird'), null);
  assert.equal(normalizeLaunchMode(undefined), null);
});

test('sandbox events normalize and never surface a plaintext detail', () => {
  const events = normalizeSandboxEvents([
    { id: 2, kind: 'egress_deny', decision: 'deny', detail: 'vault:v2:e1:abc', count: 3, ts_ms: 1000, bridge_id: 'b' },
    { id: 1, kind: 'egress_deny', detail: 'evil.example.com', ts_ms: 900 },
  ]);
  assert.equal(events.length, 2);
  assert.equal(events[0].detail, 'vault:v2:e1:abc');
  assert.equal(events[0].count, 3);
  assert.equal(events[1].detail, '', 'plaintext detail dropped');
  assert.equal(events[1].count, 1);
  assert.deepEqual(normalizeSandboxEvents(null), []);
});

test('only the typed detail wrapper for the same kind is shown', () => {
  const wrap = (kind: string, detail: unknown, type = 'sandbox_event_detail') => JSON.stringify({ type, kind, detail });
  assert.equal(parseSandboxDetail(wrap('egress_deny', 'evil.example.com:443'), 'egress_deny'), 'evil.example.com:443');
  assert.equal(parseSandboxDetail(wrap('egress_allow', 'x'), 'egress_deny'), null, 'other kind');
  assert.equal(parseSandboxDetail(wrap('egress_deny', 'x', 'chat_message'), 'egress_deny'), null, 'other record type');
  assert.equal(parseSandboxDetail(wrap('egress_deny', 42), 'egress_deny'), null, 'non-string detail');
  assert.equal(parseSandboxDetail('evil.example.com', 'egress_deny'), null, 'not JSON');
  assert.equal(parseSandboxDetail('[1]', 'egress_deny'), null);
});

test('event kinds have human labels and tones', () => {
  assert.deepEqual(sandboxEventLabel('egress_deny'), { label: 'Network blocked', tone: 'warning' });
  assert.equal(sandboxEventLabel('launch_failed').tone, 'danger');
  assert.equal(sandboxEventLabel('something_new').label, 'something_new');
});

// ---- Render tests (jsdom + the real RTK Query store) ----

type Hub = Record<string, { launch_mode: string; events: any[] }>;

async function withDom(hub: Hub, run: (env: { store: any; render: (el: React.ReactElement) => Promise<HTMLElement>; gets: string[]; urls: string[] }) => Promise<void>) {
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/', pretendToBeVisual: true });
  const names = ['window', 'document', 'HTMLElement', 'Node', 'Element', 'navigator', 'IS_REACT_ACT_ENVIRONMENT', 'fetch',
    'requestAnimationFrame', 'cancelAnimationFrame'];
  const previous: any = Object.fromEntries(names.map((n) => [n, Object.getOwnPropertyDescriptor(globalThis, n)]));
  const install = (name: string, value: any) => Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
  install('window', dom.window); install('document', dom.window.document); install('HTMLElement', dom.window.HTMLElement);
  install('Node', dom.window.Node); install('Element', dom.window.Element); install('navigator', dom.window.navigator);
  install('IS_REACT_ACT_ENVIRONMENT', true);
  // RTK's auto-batch enhancer schedules notifications on animation frames.
  install('requestAnimationFrame', (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 1));
  install('cancelAnimationFrame', (id: any) => clearTimeout(id));
  const gets: string[] = [];
  const urls: string[] = [];
  install('fetch', async (input: any) => {
    const full = new URL(String(input?.url ?? input), 'http://localhost');
    const path = full.pathname;
    gets.push(path);
    urls.push(path + full.search);
    const m = /\/agent-instances\/([^/]+)\/sandbox-events$/.exec(path);
    const body = m && hub[decodeURIComponent(m[1])] ? { data: hub[decodeURIComponent(m[1])] } : { error: { code: 'not_found' } };
    const status = m && hub[decodeURIComponent(m[1])] ? 200 : 404;
    return { ok: status === 200, status, headers: { get: () => 'application/json' }, text: async () => JSON.stringify(body), json: async () => body } as any;
  });
  const store = await makeVaultStore();
  const roots: any[] = [];
  const render = async (el: React.ReactElement) => {
    const host = dom.window.document.createElement('div');
    dom.window.document.body.appendChild(host);
    const root = createRoot(host);
    roots.push(root);
    await act(async () => { root.render(React.createElement(Provider, { store }, el)); });
    for (let i = 0; i < 5; i++) await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
    return host;
  };
  try {
    await run({ store, render, gets, urls });
  } finally {
    for (const r of roots) await act(async () => r.unmount());
    for (const n of names) {
      if (previous[n]) Object.defineProperty(globalThis, n, previous[n]);
      else delete (globalThis as any)[n];
    }
  }
}

const pillMode = (host: HTMLElement) =>
  host.querySelector('[data-debug-id="conversation-thread-execution-pill"]')?.getAttribute('data-execution-mode') ?? null;

test('the pill badges each instance by its launch mode, not its chain', async () => {
  // A sandbox chain: the worker launched sandboxed, its coordinator on the host.
  // A host chain's agent: host. The hub reports each instance's recorded mode.
  const hub: Hub = {
    inst_worker: { launch_mode: 'sandbox', events: [] },
    inst_coordinator: { launch_mode: 'host', events: [] },
    inst_host_chain: { launch_mode: 'host', events: [] },
  };
  await withDom(hub, async ({ render }) => {
    const worker = await render(React.createElement(InstanceExecutionModePill, { instanceId: 'inst_worker' }));
    const coordinator = await render(React.createElement(InstanceExecutionModePill, { instanceId: 'inst_coordinator' }));
    const hostChain = await render(React.createElement(InstanceExecutionModePill, { instanceId: 'inst_host_chain' }));
    assert.equal(pillMode(worker), 'sandbox');
    assert.match(worker.textContent ?? '', /Sandboxed/);
    assert.equal(pillMode(coordinator), 'host', 'a sandbox chain coordinator is badged as host');
    assert.match(coordinator.textContent ?? '', /Full machine access/);
    assert.equal(pillMode(hostChain), 'host');
  });
});

test('an unknown launch mode (fetch failed) is badged as host, never hidden', async () => {
  await withDom({}, async ({ render }) => {
    const host = await render(React.createElement(InstanceExecutionModePill, { instanceId: 'inst_missing' }));
    assert.equal(pillMode(host), 'host');
    assert.equal(host.querySelector('[data-debug-id="conversation-thread-execution-pill"]')?.getAttribute('data-execution-mode-known'), 'false');
    assert.match(host.querySelector('[data-debug-id="conversation-thread-execution-pill"]')?.getAttribute('title') ?? '', /unknown/);
  });
});

test('the pill asks only for the launch mode (limit=1)', async () => {
  const hub: Hub = { inst_worker: { launch_mode: 'sandbox', events: [] } };
  await withDom(hub, async ({ render, urls }) => {
    await render(React.createElement(InstanceExecutionModePill, { instanceId: 'inst_worker' }));
    assert.ok(urls.some((u) => u.endsWith('/inst_worker/sandbox-events?limit=1')), urls.join(','));
  });
});

test('timeline list renders labels, counts and the injected detail; host shows the host notice', async () => {
  await withDom({}, async ({ render }) => {
    const events = normalizeSandboxEvents([
      { id: 2, kind: 'egress_deny', decision: 'deny', detail: 'vault:v2:e1:abc', count: 3, ts_ms: 2000 },
      { id: 1, kind: 'spawn', detail: '', ts_ms: 1000 },
    ]);
    const seen: string[] = [];
    const list = await render(React.createElement(SandboxTimelineList, {
      events, launchMode: 'sandbox',
      renderDetail: (e) => { seen.push(e.kind); return React.createElement('span', { 'data-test': 'detail' }, `D:${e.kind}`); },
    }));
    const rows = [...list.querySelectorAll('[data-debug-id="sandbox-timeline-event"]')];
    assert.deepEqual(rows.map((r) => r.getAttribute('data-kind')), ['egress_deny', 'spawn']);
    assert.match(rows[0].textContent ?? '', /Network blocked/);
    assert.match(rows[0].textContent ?? '', /×3/);
    assert.match(rows[0].textContent ?? '', /D:egress_deny/);
    assert.deepEqual(seen, ['egress_deny'], 'detail renderer only for rows with a sealed detail');

    const hostList = await render(React.createElement(SandboxTimelineList, { events: [], launchMode: 'host' }));
    assert.ok(hostList.querySelector('[data-debug-id="sandbox-timeline-host"]'));
    // Relaunched on the host: earlier sandbox events stay visible under the notice.
    const hostWithHistory = await render(React.createElement(SandboxTimelineList, { events, launchMode: 'host', renderDetail: () => null }));
    assert.ok(hostWithHistory.querySelector('[data-debug-id="sandbox-timeline-host"]'));
    assert.equal(hostWithHistory.querySelectorAll('[data-debug-id="sandbox-timeline-event"]').length, 2);
    assert.match(hostWithHistory.textContent ?? '', /earlier sandboxed runs/);
    const empty = await render(React.createElement(SandboxTimelineList, { events: [], launchMode: 'sandbox' }));
    assert.ok(empty.querySelector('[data-debug-id="sandbox-timeline-empty"]'));
  });
});

test('timeline decrypts and shows only the typed wrapper detail; foreign sealed values render nothing', async () => {
  const hub: Hub = { inst_worker: { launch_mode: 'sandbox', events: [] } };
  await withDom(hub, async ({ store, render }) => {
    await unlockVault(store, '63'.repeat(32));
    const key = getActiveVaultKey();
    const good = await encryptVaultText(JSON.stringify({ type: 'sandbox_event_detail', kind: 'egress_deny', detail: 'evil.example.com:443' }), key);
    const wrongKind = await encryptVaultText(JSON.stringify({ type: 'sandbox_event_detail', kind: 'egress_allow', detail: 'other.example.com' }), key);
    const foreign = await encryptVaultText('a lifted chat message', key);
    hub.inst_worker.events = [
      { id: 3, kind: 'egress_deny', decision: 'deny', detail: good, ts_ms: 3000 },
      { id: 2, kind: 'egress_deny', decision: 'deny', detail: wrongKind, ts_ms: 2000 },
      { id: 1, kind: 'capability_refused', decision: 'refused', detail: foreign, ts_ms: 1000 },
    ];
    const host = await render(React.createElement(SandboxTimeline, { instanceId: 'inst_worker' }));
    const rows = [...host.querySelectorAll('[data-debug-id="sandbox-timeline-event"]')];
    assert.equal(rows.length, 3);
    assert.equal(rows[0].querySelector('[data-debug-id="sandbox-timeline-detail"]')?.textContent, 'evil.example.com:443');
    assert.equal(rows[1].querySelector('[data-debug-id="sandbox-timeline-detail"]'), null, 'wrapper for another kind hidden');
    assert.equal(rows[2].querySelector('[data-debug-id="sandbox-timeline-detail"]'), null, 'non-wrapper plaintext hidden');
    assert.doesNotMatch(host.textContent ?? '', /lifted chat message|other\.example\.com|vault:v2:/);
  });
});

test('host instances fetch once and show the host notice (no polling subscription)', async () => {
  const hub: Hub = { inst_coordinator: { launch_mode: 'host', events: [] } };
  await withDom(hub, async ({ store, render, gets }) => {
    const host = await render(React.createElement(SandboxTimeline, { instanceId: 'inst_coordinator' }));
    assert.ok(host.querySelector('[data-debug-id="sandbox-timeline-host"]'));
    assert.equal(gets.filter((p) => p.endsWith('/inst_coordinator/sandbox-events')).length, 1);
  });
});
