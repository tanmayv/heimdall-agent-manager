// EMB-5 (REQ-EMB-6/7): the per-bridge Semantic search switch on
// Settings → Bridges → <bridge>.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_bridge_semantic_search_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';

import {
  formatMegabytes,
  parseEmbeddingReply,
  semanticPlatformUnsupported,
  semanticRequirements,
  semanticState,
  semanticStatus,
  semanticSwitchBody,
  suggestedIdleOnly,
  type EmbeddingReply,
} from '../src/ui/components/settings/semanticSearch.ts';

const dom = new JSDOM('<!doctype html><html><body></body></html>', { url: 'https://hub.example.test/' });
for (const [key, value] of Object.entries({ window: dom.window, document: dom.window.document,
  HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, IS_REACT_ACT_ENVIRONMENT: true })) {
  Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
}
const { createRoot } = await import('react-dom/client');
const { default: BridgeSemanticSearch } = await import('../src/ui/components/settings/BridgeSemanticSearch.tsx');

const SMALL = { tier: 'small', id: 'bge-small-en-v1.5', dims: 384, bytes: 24808576 };
const MODELS = [SMALL, { tier: 'medium', id: 'bge-base-en-v1.5', dims: 768, bytes: 68348448 }];
const OFF = { tier: 'none', model: '', idle_only: false };
const ON = { tier: 'small', model: 'bge-small-en-v1.5', idle_only: false };

function reply(extra: Partial<EmbeddingReply>): EmbeddingReply {
  return { config: ON, status: 'pending', models: MODELS, ...extra };
}

test('status reads as words from the EMB-4 fields', () => {
  assert.equal(formatMegabytes(24808576), '25 MB');
  assert.equal(semanticStatus(reply({ config: OFF, state: 'off' })).text, 'Off. Search uses keywords only.');
  const dl = semanticStatus(reply({ state: 'downloading', download_bytes: 12_000_000, download_total: 24808576 }));
  assert.equal(dl.text, 'Downloading model 12 MB / 25 MB');
  assert.equal(dl.progress, 48);
  const build = semanticStatus(reply({ state: 'building', vectors_built: 1240, vectors_total: 8000 }));
  assert.equal(build.text, 'Building vectors 1,240 / 8,000');
  assert.equal(build.progress, 16);
  assert.equal(semanticStatus(reply({ state: 'building', status: 'locked', vectors_total: 0 })).text, 'Building vectors. Waiting for the vault to unlock.');
  assert.deepEqual(semanticStatus(reply({ state: 'ready', status: 'ready' })), { state: 'ready', tone: 'success', text: 'Ready. Search ranks results by meaning and keywords.' });
  const failed = semanticStatus(reply({ state: 'error', last_error: 'The model download failed. It is retried in a minute.' }));
  assert.equal(failed.tone, 'danger');
  assert.equal(failed.text, 'The model download failed. It is retried in a minute.');
  assert.equal(semanticStatus(reply({ state: 'unsupported', last_error: 'No usable worker.' })).text, 'No usable worker.');
});

test('a pre-EMB-4 bridge without state maps its legacy status word', () => {
  assert.equal(semanticState({ config: OFF, status: 'disabled', models: MODELS }), 'off');
  assert.equal(semanticState({ config: ON, status: 'ready', models: MODELS }), 'ready');
  assert.equal(semanticState({ config: ON, status: 'unavailable', models: MODELS }), 'error');
  assert.equal(semanticState({ config: ON, status: 'unsupported', models: MODELS }), 'unsupported');
  assert.equal(semanticState({ config: ON, status: 'pending', models: MODELS }), 'building');
  assert.throws(() => parseEmbeddingReply({ data: { status: 'ready' } }));
  assert.equal(parseEmbeddingReply({ data: reply({ state: 'ready' }) }).state, 'ready');
});

test('On is the small tier; idle-only is suggested from the host type; platforms without a worker are named', () => {
  assert.deepEqual(semanticSwitchBody(true, true), { tier: 'small', model: '', idle_only: true });
  assert.deepEqual(semanticSwitchBody(false, true), { tier: 'none', model: '', idle_only: true });
  assert.equal(suggestedIdleOnly({ machine_os: 'darwin' }, false), true);
  assert.equal(suggestedIdleOnly({ machine_os: 'macOS' }, false), true);
  assert.equal(suggestedIdleOnly({ machine_os: 'linux', target: 'linux-x64' }, true), true, 'the desktop app’s own bridge');
  assert.equal(suggestedIdleOnly({ machine_os: 'linux', target: 'linux-x64' }, false), false);
  assert.match(semanticPlatformUnsupported({ machine_os: 'windows' }), /Windows/);
  assert.match(semanticPlatformUnsupported({ machine_os: 'linux', target: 'termux-arm64' }), /Termux/);
  assert.match(semanticPlatformUnsupported({ os: 'android' }), /Android/);
  assert.equal(semanticPlatformUnsupported({ machine_os: 'linux', target: 'linux-arm64' }), '');
  assert.equal(semanticPlatformUnsupported({ machine_os: 'darwin', target: 'darwin-arm64' }), '');
});

test('requirements say what the user must do before turning semantic search on', () => {
  const met = (reqs: ReturnType<typeof semanticRequirements>) => Object.fromEntries(reqs.map((r) => [r.id, r.met]));
  const off = semanticRequirements({ online: true, platformReason: '', reply: reply({ config: OFF, status: 'disabled', state: 'off' }) });
  assert.deepEqual(off.map((r) => r.id), ['online', 'platform', 'worker', 'vault', 'download']);
  assert.deepEqual(met(off), { online: true, platform: true, worker: undefined, vault: undefined, download: undefined });
  assert.match(off.find((r) => r.id === 'download')!.text, /bge-small-en-v1\.5 model \(25 MB\) once/);
  const offline = semanticRequirements({ online: false, platformReason: '' });
  assert.equal(met(offline).online, false);
  assert.match(offline[0].text, /start ham-bridge/);
  const windows = semanticRequirements({ online: true, platformReason: 'not on Windows' });
  assert.equal(met(windows).platform, false);
  const noWorker = semanticRequirements({ online: true, platformReason: '', reply: reply({ state: 'unsupported', status: 'unsupported', last_error: 'No worker.' }) });
  assert.equal(met(noWorker).worker, false);
  assert.match(noWorker.find((r) => r.id === 'worker')!.text, /Update this bridge/);
  const locked = semanticRequirements({ online: true, platformReason: '', reply: reply({ state: 'building', status: 'locked', worker: 'bundle', download_bytes: SMALL.bytes, download_total: SMALL.bytes }) });
  assert.deepEqual(met(locked), { online: true, platform: true, worker: true, vault: false, download: true });
  assert.match(locked.find((r) => r.id === 'vault')!.text, /Unlock this bridge's vault/);
  const badPin = semanticRequirements({ online: true, platformReason: '', reply: reply({ state: 'error', download_bytes: SMALL.bytes, download_total: SMALL.bytes }) });
  assert.equal(met(badPin).download, undefined, 'a failed download is not shown as done');
  const ready = semanticRequirements({ online: true, platformReason: '', reply: reply({ state: 'ready', status: 'ready', worker: 'bundle', download_bytes: SMALL.bytes, download_total: SMALL.bytes }) });
  assert.ok(ready.every((r) => r.met === true));
});

type Req = { path: string; method: string; body: any };

async function render(props: Record<string, unknown>, respond: (req: Req) => EmbeddingReply | Response) {
  const container = dom.window.document.createElement('div');
  dom.window.document.body.replaceChildren(container);
  const previousFetch = globalThis.fetch;
  const requests: Req[] = [];
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const req = { path: String(input), method: init.method || 'GET', body: init.body ? JSON.parse(init.body) : null };
    requests.push(req);
    const out = respond(req);
    return out instanceof Response ? out : Response.json({ data: out });
  }) as typeof fetch;
  const root = createRoot(container);
  await act(async () => { root.render(React.createElement(BridgeSemanticSearch, { bridgeId: 'brg-1', bridge: { machine_os: 'linux', target: 'linux-x64' }, online: true, pollMs: 20, ...props })); });
  await act(async () => { await new Promise((resolve) => setTimeout(resolve, 0)); });
  const q = (suffix: string) => container.querySelector(`[data-debug-id="settings-bridge-semantic-brg-1${suffix}"]`) as HTMLElement;
  const close = () => { act(() => root.unmount()); globalThis.fetch = previousFetch; };
  return { container, requests, q, close };
}

const click = async (el: HTMLElement) => { await act(async () => { el.click(); await new Promise((resolve) => setTimeout(resolve, 0)); }); };

test('turning On saves the small tier with the suggested idle-only and shows progress, then Ready', async () => {
  let current: EmbeddingReply = reply({ config: OFF, status: 'disabled', state: 'off' });
  let polls = 0;
  const view = await render({ bridge: { machine_os: 'darwin', target: 'darwin-arm64' } }, (req) => {
    if (req.method === 'PUT') {
      current = reply({ config: { ...req.body, model: SMALL.id }, state: 'downloading', download_bytes: 12_000_000, download_total: SMALL.bytes });
    } else if (current.state === 'downloading' && ++polls >= 1) {
      current = reply({ state: 'building', vectors_built: 1240, vectors_total: 8000 });
    } else if (current.state === 'building') {
      current = reply({ state: 'ready', status: 'ready', worker: 'bundle', worker_version: 'ham-embedding 1 protocol=1' });
    }
    return current;
  });
  try {
    assert.equal(view.requests[0].path, '/api/v1/bridges/brg-1/fleet/embedding');
    const toggle = view.q('-toggle') as HTMLButtonElement;
    assert.equal(toggle.getAttribute('role'), 'switch');
    assert.equal(toggle.getAttribute('aria-checked'), 'false');
    assert.match(view.q('-status').textContent!, /Off\. Search uses keywords only\./);
    assert.match(view.q('-requirements').textContent!, /Before you turn it on/);
    assert.equal(view.q('-requirement-online').dataset.met, 'true');
    assert.match(view.q('-next-step').textContent!, /Turn on the switch to start/);
    await click(toggle);
    const put = view.requests.find((r) => r.method === 'PUT')!;
    assert.deepEqual(put.body, { tier: 'small', model: '', idle_only: true }, 'macOS suggests idle-only');
    assert.equal(toggle.getAttribute('aria-checked'), 'true');
    assert.equal(view.q('-status').textContent, 'Downloading model 12 MB / 25 MB');
    assert.ok(view.container.querySelector('[role="progressbar"]'));
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 60)); });
    assert.equal(view.q('-status').textContent, 'Building vectors 1,240 / 8,000');
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 60)); });
    assert.match(view.q('-status').textContent!, /^Ready\. /);
    assert.equal(view.container.querySelector('[role="progressbar"]'), null, 'no progress once Ready');
    assert.equal(view.q('').dataset.state, 'ready');
    assert.equal(view.q('-requirements'), null, 'requirements hide once it works');
    const settled = view.requests.length;
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 60)); });
    assert.equal(view.requests.length, settled, 'polling stops at Ready');
  } finally { view.close(); }
});

test('Details edits idle-only and shows the model; turning Off sends tier none', async () => {
  let current: EmbeddingReply = reply({ state: 'ready', status: 'ready', worker: 'bundle', worker_version: 'v1' });
  const view = await render({}, (req) => {
    if (req.method === 'PUT') current = reply({ config: req.body.tier === 'none' ? { ...req.body } : { ...req.body, model: SMALL.id }, state: req.body.tier === 'none' ? 'off' : 'ready', status: req.body.tier === 'none' ? 'disabled' : 'ready' });
    return current;
  });
  try {
    assert.equal(view.q('-details'), null);
    await click(view.q('-details-toggle'));
    assert.match(view.q('-model').textContent!, /bge-small-en-v1\.5 · 25 MB/);
    assert.match(view.q('-details').textContent!, /Suggested off for this bridge/);
    const idle = view.q('-idle-only') as HTMLInputElement;
    assert.equal(idle.checked, false);
    await click(idle);
    assert.deepEqual(view.requests.at(-1)!.body, { tier: 'small', model: 'bge-small-en-v1.5', idle_only: true });
    await click(view.q('-toggle'));
    assert.deepEqual(view.requests.at(-1)!.body, { tier: 'none', model: '', idle_only: true }, 'Off keeps the idle-only choice');
    assert.match(view.q('-status').textContent!, /Off/);
    assert.equal((view.q('-idle-only') as HTMLInputElement).disabled, true);
  } finally { view.close(); }
});

test('unsupported bridges show the switch disabled with the reason', async () => {
  const windows = await render({ bridge: { machine_os: 'windows', target: 'windows-x64' } }, () => reply({ config: OFF, status: 'disabled', state: 'off' }));
  try {
    assert.equal((windows.q('-toggle') as HTMLButtonElement).disabled, true);
    assert.match(windows.q('-status').textContent!, /not available on Windows bridges/);
    assert.match(windows.q('-pill').textContent!, /Unavailable/);
    assert.equal(windows.q('-requirement-platform').dataset.met, 'false');
    assert.match(windows.q('-next-step').textContent!, /Fix the items marked above/);
  } finally { windows.close(); }
  const reported = await render({}, () => reply({ state: 'unsupported', status: 'unsupported', last_error: 'No ham-embedding worker that reports protocol 1 was found.' }));
  try {
    assert.match(reported.q('-status').textContent!, /No ham-embedding worker/);
    assert.match(reported.q('-requirements').textContent!, /What this bridge needs/);
    assert.equal(reported.q('-requirement-worker').dataset.met, 'false');
    assert.equal((reported.q('-toggle') as HTMLButtonElement).disabled, false, 'a CLI-enabled unsupported bridge can still be turned Off');
  } finally { reported.close(); }
});

test('a failure shows its reason and Check again re-reads; offline bridges are not queried', async () => {
  let fail = true;
  const view = await render({}, () => fail ? reply({ state: 'error', last_error: 'The downloaded model did not match its SHA-256 pin. It is retried in a minute.' }) : reply({ state: 'ready', status: 'ready' }));
  try {
    assert.match(view.q('-status').textContent!, /SHA-256 pin/);
    assert.match(view.q('-pill').textContent!, /Failed/);
    fail = false;
    await click(view.q('-retry'));
    assert.match(view.q('-status').textContent!, /^Ready\. /);
  } finally { view.close(); }
  const offline = await render({ online: false }, () => { throw new Error('must not fetch'); });
  try {
    assert.equal(offline.requests.length, 0);
    assert.equal((offline.q('-toggle') as HTMLButtonElement).disabled, true);
    assert.match(offline.q('-status').textContent!, /Connect this bridge/);
  } finally { offline.close(); }
});

test('a save error keeps the last setting and is announced', async () => {
  const view = await render({}, (req) => req.method === 'PUT'
    ? new Response(JSON.stringify({ error: { message: 'Bridge is offline' } }), { status: 503 })
    : reply({ config: OFF, status: 'disabled', state: 'off' }));
  try {
    await click(view.q('-toggle'));
    assert.equal(view.q('-toggle').getAttribute('aria-checked'), 'false');
    assert.match(view.q('-error').textContent!, /offline|Could not save/i);
  } finally { view.close(); }
});

test('polling continues while a repeated or failed read leaves the status unchanged', async () => {
  // Review finding (attempt 1): the poll only re-armed when the status text changed.
  let gets = 0;
  const building = () => reply({ state: 'building', status: 'busy', vectors_built: 0, vectors_total: 8000 });
  const view = await render({}, () => {
    gets += 1;
    if (gets <= 3) return building(); // initial read, then the same reply twice
    if (gets === 4) return new Response(JSON.stringify({ error: { message: 'Bridge busy' } }), { status: 503 });
    return reply({ state: 'ready', status: 'ready' });
  });
  try {
    assert.equal(view.q('-status').textContent, 'Building vectors 0 / 8,000');
    for (let i = 0; i < 20 && !/^Ready\. /.test(view.q('-status').textContent!); i += 1) {
      await act(async () => { await new Promise((resolve) => setTimeout(resolve, 30)); });
    }
    assert.match(view.q('-status').textContent!, /^Ready\. /);
    assert.ok(gets >= 5, `kept polling through repeated and failed reads (${gets} reads)`);
  } finally { view.close(); }
});

test('a save answered after the page moved to another bridge is ignored, and Details resets', async () => {
  const container = dom.window.document.createElement('div');
  dom.window.document.body.replaceChildren(container);
  const previousFetch = globalThis.fetch;
  let finishPut: (() => void) | undefined;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = String(input);
    if ((init.method || 'GET') === 'PUT') {
      await new Promise<void>((resolve) => { finishPut = resolve; });
      return Response.json({ data: reply({ state: 'downloading', download_bytes: 1, download_total: SMALL.bytes }) });
    }
    return Response.json({ data: url.includes('brg-2') ? reply({ config: OFF, status: 'disabled', state: 'off' }) : reply({ state: 'ready', status: 'ready' }) });
  }) as typeof fetch;
  const root = createRoot(container);
  const show = async (bridgeId: string) => act(async () => {
    root.render(React.createElement(BridgeSemanticSearch, { bridgeId, bridge: { machine_os: 'linux' }, online: true, pollMs: 1000 }));
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  const q = (id: string, suffix: string) => container.querySelector(`[data-debug-id="settings-bridge-semantic-${id}${suffix}"]`) as HTMLElement;
  try {
    await show('brg-1');
    await click(q('brg-1', '-details-toggle'));
    assert.ok(q('brg-1', '-details'));
    await act(async () => { q('brg-1', '-idle-only').click(); });
    await show('brg-2');
    assert.equal(q('brg-2', '-details'), null, 'Details does not carry over to another bridge');
    await act(async () => { finishPut!(); await new Promise((resolve) => setTimeout(resolve, 0)); });
    assert.match(q('brg-2', '-status').textContent!, /^Off\./, 'the late brg-1 reply is not shown for brg-2');
  } finally { act(() => root.unmount()); globalThis.fetch = previousFetch; }
});

test('waiting for agents shows its reason and Build now asks the bridge to build', async () => {
  const IDLE_ON = { ...ON, idle_only: true };
  const waiting = semanticStatus(reply({ config: IDLE_ON, state: 'waiting', status: 'busy', vectors_built: 10, vectors_total: 40 }));
  assert.equal(waiting.text, 'Waiting for agents to finish. 10 / 40 vectors built. Vectors build when no agent is running, or after 24 hours.');
  assert.equal(waiting.progress, 25);
  assert.equal(semanticState({ config: IDLE_ON, status: 'busy', models: MODELS }), 'building', 'an older bridge without state still reads as building');

  let current: EmbeddingReply = reply({ config: IDLE_ON, state: 'waiting', status: 'busy', vectors_total: 40,
    download_bytes: SMALL.bytes, download_total: SMALL.bytes });
  const view = await render({}, (req) => {
    if (req.method === 'POST') current = reply({ config: IDLE_ON, state: 'building', vectors_built: 12, vectors_total: 40 });
    return current;
  });
  try {
    assert.equal(view.q('').dataset.state, 'waiting');
    assert.match(view.q('-pill').textContent!, /Waiting/);
    assert.match(view.q('-status').textContent!, /^Waiting for agents to finish\./);
    await click(view.q('-build-now'));
    const post = view.requests.find((r) => r.method === 'POST')!;
    assert.equal(post.path, '/api/v1/bridges/brg-1/fleet/embedding/build');
    assert.equal(view.q('-status').textContent, 'Building vectors 12 / 40');
    assert.equal(view.q('-build-now'), null, 'Build now hides once vectors are building');
  } finally { view.close(); }
});
