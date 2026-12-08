import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import { makeVaultStore } from './helpers/vaultEndpointHarness.ts';
import {
  TOKEN_USAGE_ALL_BRIDGES, tokenUsageBucketMs, tokenUsageCost, tokenUsageFromWire, tokenUsageView,
} from '../src/ui/components/home/widgetData.ts';
import { tokenUsageFixture } from './fixtures/home-widgets/homeWidgetFixtures.ts';

const NOW = Date.UTC(2026, 11, 6, 9, 12);
const WINDOW_MS = 30 * 60 * 1000;
const labels = { 'mock-bridge-0': 'riverwood', 'mock-bridge-1': 'dawnstar', 'mock-bridge-2': 'whiterun' };

test('Token usage view sums providers across reporting bridges, largest first, with totals', () => {
  const data = tokenUsageFromWire(tokenUsageFixture('live', NOW), 1, labels);
  assert.deepEqual(data.bridges.map((bridge) => [bridge.label, bridge.enabled, bridge.windows.length]),
    [['riverwood', true, 3], ['dawnstar', true, 1], ['whiterun', false, 0]]);
  const view = tokenUsageView(data, TOKEN_USAGE_ALL_BRIDGES, NOW);
  assert.equal(view.state, 'ready');
  if (view.state !== 'ready') return;
  assert.deepEqual(view.providers.map((entry) => entry.provider), ['claude', 'codex']);
  const [claude, codex] = view.providers;
  // Six scale units of Claude (bridge 0: 2 + 1, bridge 1: 3), two of Codex.
  assert.deepEqual({ ...claude, costUsd: Math.round(claude.costUsd * 1e6) }, {
    provider: 'claude', input: 6_000, cacheRead: 120_000, cacheWrite: 12_000, output: 3_000, reasoning: 600,
    total: 141_000, costUsd: 150_000, unpriced: 0,
  });
  // Reasoning is inside output, so it never adds to the total.
  assert.equal(codex.total, codex.input + codex.cacheRead + codex.cacheWrite + codex.output);
  assert.equal(codex.unpriced, 2);
  assert.equal(view.totals.total, 188_000);
  assert.equal(view.totals.unpriced, 2);
  assert.equal(Math.round(view.totals.costUsd * 1e6), 200_000);
});

test('Token usage view narrows to one bridge and reports telemetry off per bridge or for all', () => {
  const data = tokenUsageFromWire(tokenUsageFixture('live', NOW), 1, labels);
  const one = tokenUsageView(data, 'mock-bridge-1', NOW);
  assert.equal(one.state, 'ready');
  if (one.state === 'ready') {
    assert.deepEqual(one.providers.map((entry) => [entry.provider, entry.total]), [['claude', 70_500]]);
    assert.equal(one.totals.unpriced, 0);
  }
  assert.deepEqual(tokenUsageView(data, 'mock-bridge-2', NOW), { state: 'off', bridgeId: 'mock-bridge-2' });
  const off = tokenUsageFromWire(tokenUsageFixture('opted-out', NOW), 7, labels);
  assert.deepEqual(tokenUsageView(off, TOKEN_USAGE_ALL_BRIDGES, NOW), { state: 'off', bridgeId: null });
  // Telemetry on but no usage rows: one "no usage yet" state (waiting and quiet look the same on the wire).
  const quiet = tokenUsageFromWire(tokenUsageFixture('quiet', NOW), 30, labels);
  assert.deepEqual(tokenUsageView(quiet, TOKEN_USAGE_ALL_BRIDGES, NOW), { state: 'empty' });
  assert.deepEqual(tokenUsageView(quiet, 'mock-bridge-0', NOW), { state: 'empty' });
  // Zero, negative and unknown rows are ignored rather than shown as a provider.
  const junk = tokenUsageFromWire({ window_ms: WINDOW_MS, bridges: [{ bridge_id: 'x', telemetry_enabled: true, windows: [{ window_start_ms: NOW - WINDOW_MS, rows: [
    { metric: 'usage.input_tokens', provider: 'claude', sum: 0, count: 0 },
    { metric: 'usage.output_tokens', provider: 'codex', sum: -5, count: 1 },
    { metric: 'resource.instance_count', provider: 'codex', sum: 4, count: 1 },
    { metric: 'usage.input_tokens', provider: '', sum: 9, count: 1 },
  ] }, { window_start_ms: NOW, rows: null }] }] }, 1);
  assert.deepEqual(tokenUsageView(junk, TOKEN_USAGE_ALL_BRIDGES, NOW), { state: 'empty' });
});

test('Token usage series is zero-filled per range bucket and sums to the total', () => {
  assert.deepEqual([1, 7, 30].map((days) => tokenUsageBucketMs(days as 1 | 7 | 30, WINDOW_MS) / 60000), [30, 240, 1440]);
  for (const days of [1, 7, 30] as const) {
    const view = tokenUsageView(tokenUsageFromWire(tokenUsageFixture('live', NOW), days), TOKEN_USAGE_ALL_BRIDGES, NOW);
    assert.equal(view.state, 'ready');
    if (view.state !== 'ready') continue;
    assert.equal(view.series.length, { 1: 48, 7: 42, 30: 30 }[days]);
    assert.equal(view.series.reduce((sum, point) => sum + point.tokens, 0), view.totals.total, `days=${days}`);
    assert.ok(view.series.every((point, i) => i === 0 || point.start - view.series[i - 1].start === view.bucketMs));
    assert.ok(view.series[view.series.length - 1].start <= NOW && NOW < view.series[view.series.length - 1].start + view.bucketMs);
  }
  const day = tokenUsageView(tokenUsageFromWire(tokenUsageFixture('live', NOW), 1), TOKEN_USAGE_ALL_BRIDGES, NOW);
  if (day.state === 'ready') {
    assert.equal(day.series[46].tokens, 23_500, 'latest closed window (08:30) is the second-to-last bucket');
    assert.equal(day.series[47].tokens, 0, 'the open window has no data yet');
  }
  // A window just before the first aligned bucket (inside the Hub's range) still counts.
  const early = tokenUsageFromWire({ window_ms: WINDOW_MS, bridges: [{ bridge_id: 'x', telemetry_enabled: true, windows: [
    { window_start_ms: NOW - 24 * 3600000 + 60000, rows: [{ metric: 'usage.output_tokens', provider: 'claude', sum: 7, count: 1 }] },
  ] }] }, 30);
  const earlyView = tokenUsageView(early, TOKEN_USAGE_ALL_BRIDGES, NOW);
  assert.ok(earlyView.state === 'ready' && earlyView.series.reduce((sum, point) => sum + point.tokens, 0) === 7);
});

test('Token usage cost is plain when fully priced and an estimate when any usage was unpriced', () => {
  assert.deepEqual(tokenUsageCost({ costUsd: 1.234, unpriced: 0 }).text, '$1.23');
  assert.equal(tokenUsageCost({ costUsd: 1.234, unpriced: 0 }).estimate, false);
  assert.equal(tokenUsageCost({ costUsd: 0, unpriced: 0 }).text, '$0.00');
  const partial = tokenUsageCost({ costUsd: 0.05, unpriced: 2 });
  assert.deepEqual([partial.text, partial.estimate], ['~$0.05', true]);
  assert.match(partial.title, /^Estimate: 2 requests had no price, so the cost is at least this much/);
  assert.deepEqual([tokenUsageCost({ costUsd: 0, unpriced: 1 }).text, tokenUsageCost({ costUsd: 0, unpriced: 1 }).title.includes('1 request had')], ['Unpriced', true]);
});

test('Token usage widget DOM: providers, totals, estimate, sparkline, selectors and states', async () => {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/' });
  const win = dom.window as any;
  win.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
  win.HTMLElement.prototype.scrollIntoView = function () {};
  const keys = ['window', 'document', 'HTMLElement', 'Node', 'KeyboardEvent', 'MouseEvent', 'localStorage'] as const;
  const saved = new Map(keys.map((key) => [key, (globalThis as any)[key]]));
  const savedFetch = globalThis.fetch;
  const savedAct = (globalThis as any).IS_REACT_ACT_ENVIRONMENT;
  for (const key of keys) (globalThis as any)[key] = key === 'window' ? win : key === 'document' ? win.document : win[key];
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  const requested: string[] = [];
  globalThis.fetch = async (input: any) => {
    const url = String(input?.url ?? input);
    let data: any = {};
    if (url.includes('/me/widgets/token-usage')) { requested.push(url.replace(/^.*\/me\/widgets\//, '')); data = tokenUsageFixture('live', NOW); }
    else if (/\/bridges$/.test(url)) data = Object.entries(labels).map(([bridge_id, label]) => ({ bridge_id, label, status: 'online' }));
    const text = JSON.stringify({ data });
    return { ok: true, status: 200, headers: { get: () => 'application/json' }, json: async () => JSON.parse(text), text: async () => text } as any;
  };
  const { Provider } = await import('react-redux');
  const { createRoot } = await import('react-dom/client');
  const { act } = await import('react');
  const { TokenUsageWidget } = await import('../src/ui/components/home/TokenUsageWidget.tsx');
  const store = await makeVaultStore();
  const root = createRoot(win.document.getElementById('root'));
  const get = (id: string) => win.document.querySelector('[data-debug-id="' + id + '"]') as HTMLElement;
  const settle = async () => act(async () => { await new Promise((resolve) => setTimeout(resolve, 80)); });
  const render = async (children: React.ReactNode) => {
    await act(async () => root.render(React.createElement(Provider, { store }, children)));
    await settle();
  };
  try {
    // Live: reads the endpoint for 24 h and shows All bridges by default.
    await render(React.createElement(TokenUsageWidget, { now: NOW }));
    assert.deepEqual(requested, ['token-usage?days=1']);
    const widget = get('home-widget-token-usage');
    assert.match(widget.textContent!, /Token usage by provider/);
    assert.match(get('home-token-usage-bridge').textContent!, /All bridges/);
    assert.equal(get('home-token-usage-range-1').getAttribute('aria-pressed'), 'true');
    const claude = get('home-token-usage-provider-claude');
    assert.match(claude.textContent!, /^Claude Code141K\$0\.15/);
    assert.match(claude.textContent!, /Input 6K.*Cache read 120K.*Cache write 12K.*Output 3K.*Reasoning 600/);
    assert.equal(get('home-token-usage-provider-claude-estimate'), null);
    assert.equal(get('home-token-usage-provider-codex-cost').textContent, '~$0.05');
    assert.equal(get('home-token-usage-provider-codex-estimate').textContent, 'Estimate');
    assert.match(get('home-token-usage-totals').textContent!, /^Total188K~\$0\.20Estimate/);
    assert.ok(get('home-token-usage-sparkline'));
    assert.match(get('home-token-usage-sparkline').getAttribute('aria-label')!, /^Tokens over the last 24 hours: 188,000 in total/);
    assert.doesNotMatch(widget.textContent!, /[·•→←]/u, 'no text glyph separators');
    // Range buttons refetch with the chosen days.
    await act(async () => get('home-token-usage-range-7').click());
    await settle();
    assert.deepEqual(requested, ['token-usage?days=1', 'token-usage?days=7']);
    assert.equal(get('home-token-usage-range-7').getAttribute('aria-pressed'), 'true');
    assert.match(get('home-widget-token-usage').textContent!, /Total tokens, the last 7 days/);

    // Supplied resources: single bridge narrowing is covered by the view tests; here the states.
    const supplied = (state: Parameters<typeof tokenUsageFixture>[0]) => ({ status: 'ready' as const, data: tokenUsageFromWire(tokenUsageFixture(state, NOW), 1, labels) });
    await render(React.createElement(TokenUsageWidget, { resource: supplied('opted-out'), now: NOW }));
    assert.match(get('home-widget-token-usage').textContent!, /Telemetry is off for every bridge/);
    assert.equal(get('home-token-usage-settings-link').getAttribute('href'), '#/settings/telemetry');
    await render(React.createElement(TokenUsageWidget, { resource: supplied('quiet'), now: NOW }));
    assert.match(get('home-token-usage-empty').textContent!, /No token usage yet in the last 24 hours/);
    await render(React.createElement(TokenUsageWidget, { resource: supplied('empty'), now: NOW }));
    assert.match(get('home-widget-token-usage').textContent!, /No bridges yet/);
    await render(React.createElement(TokenUsageWidget, { resource: { status: 'error', message: 'Unable to load token usage' }, now: NOW }));
    assert.match(get('home-widget-token-usage').textContent!, /Unable to load token usage/);
    await render(React.createElement(TokenUsageWidget, { resource: { status: 'loading' }, now: NOW }));
    assert.match(get('home-widget-token-usage').textContent!, /Loading token usage/);
  } finally {
    await act(async () => root.unmount());
    store.dispatch((await import('../src/ui/api/heimdallApi.ts')).heimdallApi.util.resetApiState());
    globalThis.fetch = savedFetch;
    (globalThis as any).IS_REACT_ACT_ENVIRONMENT = savedAct;
    for (const [key, value] of saved) (globalThis as any)[key] = value;
    dom.window.close();
  }
});
