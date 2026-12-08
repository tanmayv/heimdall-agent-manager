import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import './ui_bridge_fleet_test.ts';
import './ui_home_task_chains_test.ts';
import { makeVaultStore } from './helpers/vaultEndpointHarness.ts';
import {
  activeWidgetChains, activityLevel, chainProgress, chainWidgetPage, summarizeActivity, activityFromWire, uptimeFromWire, fleetFromWire,
  recallFromWire, recallQuantile, recallStatus,
} from '../src/ui/components/home/widgetData.ts';
import { loadMockFleet, mockActivity, mockUptime, activityFixture, uptimeFixture, fleetFixture, recallFixture } from './fixtures/home-widgets/homeWidgetFixtures.ts';
import type { ActivityMetric } from '../src/ui/components/home/widgetData.ts';

test('Activity fixture covers 53 Sunday–Saturday weeks and reproduces the design summary', () => {
  const data = mockActivity('tasks_completed', new Date(2026, 10, 25, 12));
  assert.equal(data.days.length, 371);
  assert.equal(new Date(data.days[0].date + 'T12:00:00').getDay(), 0);
  assert.equal(new Date(data.days[370].date + 'T12:00:00').getDay(), 6);
  assert.deepEqual([data.summary.total, data.summary.best.value, data.summary.activeDays, data.summary.streakDays], [834, 17, 149, 7]);
  assert.equal(data.summary.best.date, '2026-11-16');
  assert.ok(data.days.filter((day) => day.future).every((day) => day.value === 0));
  assert.equal(mockActivity('active_chains').summary.total, undefined);
  assert.ok(typeof mockActivity('active_chains').summary.average === 'number');
});
test('Activity honors supplied level edges and handles zero history', () => {
  assert.deepEqual([0, 2, 4, 5, 9, 10, 13, 14, 30].map((value) => activityLevel(value, [0, 4, 9, 13, 18])), [0, 1, 1, 2, 2, 3, 3, 4, 4]);
  assert.deepEqual(summarizeActivity([{ date: '2026-11-25', value: 0 }], 'counter'), {
    total: 0, best: { date: '2026-11-25', value: 0 }, activeDays: 0, streakDays: 0,
  });
});
test('Chains exclude terminal states, sort by activity, page three and clamp after shrink', () => {
  const rows = Array.from({ length: 9 }, (_, index) => ({
    chainId: 'chain-' + index, status: index === 8 ? 'completed' : index === 7 ? 'archived' : 'active', updatedAt: '2026-11-' + (10 + index),
  })) as any;
  const active = activeWidgetChains(rows);
  assert.equal(active.length, 7);
  assert.deepEqual(chainWidgetPage(active, 0).rows.map((row) => row.chainId), ['chain-6', 'chain-5', 'chain-4']);
  assert.equal(chainWidgetPage(active, 1).rows.length, 3);
  assert.equal(chainWidgetPage(active, 99).rows.length, 1);
  assert.equal(chainWidgetPage(active.slice(0, 2), 99).index, 0);
  assert.equal(chainWidgetPage([], 9).start, 0);
  assert.deepEqual(chainProgress([{ state: 'done' }, { state: 'in_review' }, { state: 'in_progress' }, { state: 'ready' }]), { total: 4, done: 1, review: 1, progress: 1 });
});
test('Mock uptime includes thirty dated bars and fleet fixtures are fresh per load', async () => {
  const data = mockUptime(new Date(2026, 10, 25));
  assert.equal(data.bridges.length, 3);
  assert.ok(data.bridges.every((bridge) => bridge.days.length === 30));
  assert.equal(data.bridges[0].days[23].date, '2026-11-19');
  assert.equal(data.bridges[0].days[23].downSeconds, 2280);
  const first = await loadMockFleet(new AbortController().signal);
  first[0].overrides.length = 0;
  assert.equal((await loadMockFleet(new AbortController().signal))[0].overrides.length, 2);
});

test('Widget DOM: metrics, readouts, independent failures, overrides, tooltips and endpoint-hook chain paging', async () => {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/' });
  const win = dom.window as any;
  win.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
  win.HTMLElement.prototype.scrollIntoView = function () {};
  win.CSS = { escape: (value: string) => value.replace(/[^a-zA-Z0-9_-]/g, (char: string) => String.fromCharCode(92) + char) };
  const keys = ['window', 'document', 'HTMLElement', 'Node', 'KeyboardEvent', 'MouseEvent', 'localStorage', 'CSS'] as const;
  const saved = new Map(keys.map((key) => [key, (globalThis as any)[key]]));
  const savedFetch = globalThis.fetch;
  const savedAct = (globalThis as any).IS_REACT_ACT_ENVIRONMENT;
  for (const key of keys) (globalThis as any)[key] = key === 'window' ? win : key === 'document' ? win.document : win[key];
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  globalThis.fetch = async (input: any) => {
    const url = String(input?.url ?? input);
    let data: any = {};
    if (url.includes('/me/widgets/activity')) data = activityFixture(new URL(url, 'http://localhost').searchParams.get('metric') as ActivityMetric);
    else if (url.includes('/me/widgets/uptime')) data = uptimeFixture();
    else if (url.includes('/me/widgets/recall')) { assert.match(url, /days=7/); data = recallFixture('live', Date.now()); }
    else if (/\/bridges$/.test(url)) data = fleetFixture().bridges;
    else if (url.includes('/task-chains?')) data = Array.from({ length: 9 }, (_, index) => ({
      chain_id: 'chain-' + index, title: 'Chain ' + index, status: index === 8 ? 'completed' : index === 7 ? 'archived' : 'active',
      updated_at: '2026-11-' + (10 + index), task_count: 4, completed_task_count: 1,
      // The list's delivery rollup carries the per-state counts the cards show.
      task_counts_by_state: { done: 1, in_review: 1, in_progress: 1, ready: 1 },
    }));
    else if (/\/task-chains\/chain-\d/.test(url)) data = { chain_id: url.match(/\/task-chains\/(chain-\d+)/)![1], members: [], tasks: [{ task_id: 'a', state: 'done' }, { task_id: 'b', state: 'in_review' }, { task_id: 'c', state: 'in_progress' }, { task_id: 'd', state: 'ready' }] };
    const text = JSON.stringify({ data });
    return { ok: true, status: 200, headers: { get: () => 'application/json' }, json: async () => JSON.parse(text), text: async () => text } as any;
  };
  const { Provider } = await import('react-redux');
  const { createRoot } = await import('react-dom/client');
  const { act } = await import('react');
  const { ActivityWidget } = await import('../src/ui/components/home/ActivityWidget.tsx');
  const { UptimeWidget } = await import('../src/ui/components/home/UptimeWidget.tsx');
  const { FleetWidget } = await import('../src/ui/components/home/FleetWidget.tsx');
  const { TaskChainsWidget } = await import('../src/ui/components/home/TaskChainsWidget.tsx');
  const { RecallWidget } = await import('../src/ui/components/home/RecallWidget.tsx');
  const { HomeHeader } = await import('../src/ui/components/home/HomePage.tsx');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const store = await makeVaultStore();
  const root = createRoot(win.document.getElementById('root'));
  const doc = win.document;
  const get = (id: string) => doc.querySelector('[data-debug-id="' + id + '"]') as HTMLElement;
  const settle = async () => act(async () => { await new Promise((resolve) => setTimeout(resolve, 80)); });
  const render = async (children: React.ReactNode) => {
    await act(async () => root.render(React.createElement(Provider, { store }, children)));
    await settle();
  };
  const click = async (id: string) => { assert.ok(get(id), id); await act(async () => get(id).click()); await settle(); };
  try {
    let edits = 0;
    await render(React.createElement(React.Fragment, null,
      React.createElement(HomeHeader, { editing: false, onEdit: () => edits++ }),
      React.createElement(ActivityWidget), React.createElement(UptimeWidget), React.createElement(FleetWidget, { resource: { status: 'ready', data: fleetFromWire(fleetFixture()) } }), React.createElement(TaskChainsWidget),
      React.createElement(RecallWidget),
    ));
    // Recall reads /me/widgets/recall and labels bridges from /bridges.
    const recall = get('home-widget-recall');
    assert.equal(get('home-recall-status').textContent, 'Ready');
    assert.doesNotMatch(recall.textContent!, /Semantic share/);
    assert.equal(get('home-recall-messages').querySelectorAll('[data-debug-id="home-recall-messages-day"]').length, 7);
    assert.equal(get('home-recall-tasks').querySelectorAll('[data-debug-id="home-recall-tasks-day"]').length, 7);
    assert.match(get('home-recall-messages').textContent!, /New hint.*Already sent.*Found but not sent.*No hint/s);
    assert.match(get('home-recall-tasks').textContent!, /Prior work attached.*Nothing relevant.*Not loaded/s);
    assert.match(recall.textContent!, /Updated \d+ min ago, 30-minute windows/);
    assert.equal(get('home-recall-grafana').getAttribute('href'), 'https://grafana.example.net/d/heimdall-recall?var-bridge=mock-bridge-0');
    assert.equal(get('home-recall-grafana').getAttribute('rel'), 'noopener noreferrer');
    assert.ok(get('home-recall-sparkline'));
    assert.match(get('home-recall-bridge').textContent!, /riverwood/);
    assert.equal(get('home-title').textContent, 'Overview');
    assert.doesNotMatch(doc.querySelector('.home-header')!.textContent!, /fleet stands|day|Mon|Tue|Wed|Thu|Fri|Sat|Sun/);
    assert.equal(get('home-new-shell').getAttribute('href'), '#/new?intent=shell');
    assert.equal(get('home-new-conversation').getAttribute('href'), '#/new?intent=agent');
    await click('home-layout-edit'); assert.equal(edits, 1);
    assert.match(get('home-widget-activity').textContent!, /834/);
    assert.equal(get('home-activity-heatmap').querySelectorAll('rect').length, 371);
    await click('home-activity-metric-active-chains');
    assert.equal(get('home-activity-metric-active-chains').getAttribute('aria-pressed'), 'true');
    assert.match(get('home-widget-activity').textContent!, /Daily average/);
    const readout = () => get('home-widget-activity').querySelector('[aria-live]')!.textContent;
    const before = readout();
    await act(async () => get('home-activity-heatmap').dispatchEvent(new win.KeyboardEvent('keydown', { key: 'ArrowLeft', bubbles: true })));
    assert.notEqual(readout(), before);
    assert.match(get('home-widget-uptime').textContent!, /98.79%/);
    const bar = doc.querySelector('.home-uptime-partial')!;
    assert.match(bar.getAttribute('aria-label')!, /Down 38m/);
    assert.equal(bar.getAttribute('tabindex'), '0');
    assert.equal(doc.querySelectorAll('.home-uptime-bar').length, 90);
    const fleet = get('home-widget-fleet');
    assert.equal(fleet.querySelectorAll('.home-fleet-override').length, 2);
    await click('home-fleet-remove-mock-bridge-0-mock-worker');
    assert.equal(fleet.querySelectorAll('.home-fleet-override').length, 1);
    await click('home-fleet-add-override-mock-bridge-0');
    assert.equal(fleet.querySelectorAll('.home-fleet-override').length, 2);
    await click('home-fleet-default-mock-bridge-0-provider');
    const codex = [...doc.querySelectorAll('[role="option"]')].find((node: any) => node.textContent === 'Codex') as HTMLElement;
    assert.ok(codex); await act(async () => codex.click());
    assert.match(get('home-fleet-default-mock-bridge-0-model').textContent!, /gpt-6.1-sol/);
    await click('home-fleet-expand-mock-bridge-1');
    const secondBridgeToggle = get('home-fleet-expand-mock-bridge-1');
    const secondBridgePanel = doc.getElementById(secondBridgeToggle.getAttribute('aria-controls')!);
    assert.ok(secondBridgePanel, 'bridge toggle controls its complete disclosure panel');
    assert.equal(secondBridgeToggle.getAttribute('aria-expanded'), 'true');
    assert.equal(secondBridgePanel.getAttribute('aria-hidden'), 'false');
    assert.equal(secondBridgePanel.hasAttribute('inert'), false);
    assert.match(secondBridgePanel.textContent!, /No overrides/);
    assert.equal(get('home-widget-chains').querySelectorAll('article').length, 3);
    assert.match(get('home-widget-chains').textContent!, /7 active/);
    assert.match(get('home-widget-chains').querySelector('article')!.textContent!, /Running/);
    assert.match(get('home-widget-chains').textContent!, /1–3 of 7/);
    assert.match(get('home-widget-chains').querySelector('.home-chain-progress')!.getAttribute('aria-label')!, /1 of 4 tickets done, 1 in review, 1 in progress/);
    await click('home-chains-next'); assert.match(get('home-widget-chains').textContent!, /4–6 of 7/);
    await click('home-chains-next'); assert.equal(get('home-widget-chains').querySelectorAll('article').length, 1);
    assert.equal((get('home-chains-next') as HTMLButtonElement).disabled, true);
    assert.match(get('home-widget-chains').textContent!, /7 of 7/);

    await render(React.createElement(React.Fragment, null,
      React.createElement(ActivityWidget, { resource: { status: 'error', message: 'Activity unavailable' } }),
      React.createElement(UptimeWidget),
      React.createElement(FleetWidget, { resource: { status: 'loading' } }),
      React.createElement(TaskChainsWidget, { resource: { status: 'ready', data: [] } }),
    ));
    assert.match(get('home-widget-activity').textContent!, /Activity unavailable/);
    assert.match(get('home-widget-uptime').textContent!, /98.79%/);
    assert.match(get('home-widget-fleet').textContent!, /Loading fleet/);
    assert.match(get('home-widget-chains').textContent!, /No active task chains/);

    const zero = mockActivity('tasks_completed');
    zero.days.forEach((day) => { day.value = 0; }); zero.summary = summarizeActivity(zero.days, 'counter');
    await render(React.createElement(React.Fragment, null,
      React.createElement(ActivityWidget, { resource: { status: 'ready', data: zero } }),
      React.createElement(UptimeWidget, { resource: { status: 'ready', data: { connected: 0, total: 0, uptimePercent: 0, bridges: [] } } }),
      React.createElement(FleetWidget, { resource: { status: 'ready', data: [] } }),
    ));
    assert.match(get('home-widget-activity').textContent!, /No activity yet/);
    assert.equal(get('home-widget-activity').querySelectorAll('rect.home-heat-level-0').length, 371);
    assert.match(get('home-widget-uptime').textContent!, /No bridges yet/);
    assert.match(get('home-widget-fleet').textContent!, /No bridges yet/);

    // Recall states: opted out (with a settings link), waiting, empty and error.
    const labels = { 'mock-bridge-0': 'riverwood', 'mock-bridge-1': 'dawnstar' };
    const now = Date.UTC(2026, 11, 6, 9, 12);
    await render(React.createElement(RecallWidget, { resource: { status: 'ready', data: recallFromWire(recallFixture('opted-out', now), labels) }, now }));
    assert.match(get('home-widget-recall').textContent!, /Telemetry is off for this bridge/);
    assert.equal(get('home-recall-settings-link').getAttribute('href'), '#/settings/bridges?bridge=mock-bridge-0');
    assert.equal(get('home-recall-grafana'), null, 'no Grafana link without telemetry');
    await render(React.createElement(RecallWidget, { resource: { status: 'ready', data: recallFromWire(recallFixture('waiting', now), labels) }, now }));
    assert.match(get('home-widget-recall').textContent!, /Waiting for the first 30-minute window/);
    await render(React.createElement(RecallWidget, { resource: { status: 'ready', data: recallFromWire(recallFixture('empty', now), labels) }, now }));
    assert.match(get('home-widget-recall').textContent!, /No bridges yet/);
    await render(React.createElement(RecallWidget, { resource: { status: 'error', message: 'Unable to load recall health' }, now }));
    assert.match(get('home-widget-recall').textContent!, /Unable to load recall health/);
    const noGrafana = recallFromWire({ ...recallFixture('live', now), grafana_dashboard_url: '' }, labels);
    await render(React.createElement(RecallWidget, { resource: { status: 'ready', data: noGrafana }, now }));
    assert.equal(get('home-recall-grafana'), null, 'no Grafana link unless configured');
    // Hover totals: the latest day by default, then the hovered day.
    assert.match(get('home-recall-messages-detail').textContent!, /^Sun 6 Dec: 30 messages \(12 new hint, 3 already sent, 3 found but not sent, 12 no hint\)$/);
    // Found but not sent is split by reason under the bars; the tasks chart has no reasons line.
    assert.equal(get('home-recall-messages-reasons').textContent, 'Found but not sent: 1 fenced, 1 too late, 1 delivery failed');
    assert.equal(get('home-recall-tasks-reasons'), null);
    const firstDay = get('home-recall-tasks').querySelector('[data-debug-id="home-recall-tasks-day"]')!;
    await act(async () => { firstDay.dispatchEvent(new dom.window.MouseEvent('mouseover', { bubbles: true })); });
    assert.match(get('home-recall-tasks-detail').textContent!, /^Mon 30 Nov: /);
    // A week with no outcomes shows a zero state, not empty bars.
    const quiet = recallFromWire(recallFixture('live', now), labels);
    for (const day of quiet.bridges[0].days) { day.messages = { fresh: 0, sent: 0, none: 0, fenced: 0, late: 0, failed: 0 }; day.tasks = { attached: 0, empty: 0, unavailable: 0 }; }
    await render(React.createElement(RecallWidget, { resource: { status: 'ready', data: quiet }, now }));
    assert.match(get('home-recall-messages-empty').textContent!, /No messages in the last 7 days/);
    assert.match(get('home-recall-tasks-empty').textContent!, /No task leases in the last 7 days/);
    assert.match(get('home-recall-updated').textContent!, /Updated 12 min ago/);

    let attempts = 0;
    await render(React.createElement(FleetWidget, { load: async () => { if (++attempts === 1) throw new Error('Fleet unavailable'); return []; } }));
    assert.match(get('home-widget-fleet').textContent!, /Fleet unavailable/);
    await click('home-fleet-retry');
    assert.match(get('home-widget-fleet').textContent!, /No bridges yet/);
    assert.equal(attempts, 2);
    await render(React.createElement(TaskChainsWidget, { resource: { status: 'ready', data: [{ chainId: 'one', title: 'Only chain', status: 'active', updatedAt: '' }] as any } }));
    assert.equal(get('home-chains-next'), null);
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    dom.window.close();
    for (const [key, value] of saved) (globalThis as any)[key] = value;
    globalThis.fetch = savedFetch;
    (globalThis as any).IS_REACT_ACT_ENVIRONMENT = savedAct;
  }
});

test('Wire-shaped fixtures round-trip sparse days, summary names and bridge settings through response adapters', () => {
  const today = new Date(2026, 10, 25, 12);
  const activity = activityFixture('tasks_completed', today);
  assert.ok(activity.days.length < 371);
  assert.equal(activity.summary.active_days, 149);
  assert.equal(activityFromWire(activity).summary.total, 834);
  const uptime = uptimeFixture(today);
  assert.equal(uptime.fleet.uptime_pct, 98.79);
  assert.equal(uptime.bridges[0].days.length, 30);
  assert.equal(uptimeFromWire(uptime, today).bridges[0].days.length, 30);
  // Hub shape: UTC day keys, unobserved days stay unknown, empty connected_since is not NaN.
  const hub = uptimeFromWire({ tz: 'UTC', window_days: 2, fleet: { connected: 1, total: 1, uptime_pct: 100 },
    bridges: [{ bridge_id: 'b', label: 'b', status: 'online', connected_since: '', uptime_pct: 100, incidents: 0, days: [{ date: '2026-12-06', down_s: 0, state: 'up' }] }] }, new Date(Date.UTC(2026, 11, 6, 23, 30)));
  assert.deepEqual(hub.bridges[0].days.map((day) => [day.date, day.state]), [['2026-12-05', 'none'], ['2026-12-06', 'up']]);
  assert.equal(hub.bridges[0].connectedFor, '');
  const fleet = fleetFixture();
  assert.equal(fleet.defaults['mock-bridge-0'].provider, 'claude');
  assert.equal(fleet.overrides['mock-bridge-0'][0].agent_id, 'mock-worker');
  assert.equal(fleetFromWire(fleet)[0].overrides[0].agent, 'Worker');
});

test('Recall p50/p95 match the Hub estimate and the status never averages worker states', () => {
  // Same cases as http.test_telemetry_histogram_quantile (contracts.telemetry_histogram_quantile).
  const row = { count: 10, min: 2, max: 40, buckets: [0, 2, 6, 2, 0, 0, 0, 0] };
  assert.equal(recallQuantile(row, 0.5), 12.5);
  assert.equal(recallQuantile(row, 0.95), 40);
  assert.equal(recallQuantile({ count: 4, min: 0.2, max: 0.9, buckets: [4, 0, 0, 0, 0, 0, 0, 0] }, 0.5), 0.5);
  assert.equal(recallQuantile({ count: 2, min: 1200, max: 3800, buckets: [0, 0, 0, 0, 0, 0, 0, 2] }, 0.5), 2400);
  assert.equal(recallQuantile({ count: 0, min: 0, max: 0, buckets: [] }, 0.5), null);
  assert.deepEqual([[2, 2], [1, 2], [0, 0], [2, 3], [0, 1]].map(([min, max]) => recallStatus({ min, max })), ['ready', 'warming', 'off', 'unavailable', 'warming']);
});

test('Recall wire adapter keeps the latest window, gaps and opted-out bridges', () => {
  const now = Date.UTC(2026, 11, 6, 9, 12);
  const data = recallFromWire(recallFixture('live', now), { 'mock-bridge-0': 'riverwood' });
  assert.equal(data.grafanaUrl, 'https://grafana.example.net/d/heimdall-recall');
  const [live, off] = data.bridges;
  assert.equal(live.label, 'riverwood');
  assert.equal(off.label, 'mock-bridge-1', 'falls back to the id without a label');
  assert.equal(live.series.length, 48);
  assert.equal(live.updatedAt, Date.UTC(2026, 11, 6, 9, 0));
  assert.equal(live.latest!.status, 'ready');
  assert.equal(live.latest!.docs, 1859);
  assert.equal(live.latest!.workerBytes, 431_000_000);
  assert.equal('semanticShare' in live.latest!, false);
  // Seven UTC days ending with the latest window's day, summed from the windows.
  assert.deepEqual(live.days.map((day) => new Date(day.day).toISOString().slice(0, 10)),
    ['2026-11-30', '2026-12-01', '2026-12-02', '2026-12-03', '2026-12-04', '2026-12-05', '2026-12-06']);
  // 30 Nov is a full day of 48 windows; 6 Dec ends with the 08:30 window (18 windows).
  assert.deepEqual(live.days[0].messages, { fresh: 36, sent: 8, none: 32, fenced: 2, late: 3, failed: 1 });
  assert.deepEqual(live.days[0].tasks, { attached: 10, empty: 7, unavailable: 0 });
  assert.deepEqual(live.days[6].messages, { fresh: 12, sent: 3, none: 12, fenced: 1, late: 1, failed: 1 });
  assert.equal(live.days[6].tasks.attached, 16);
  assert.ok(live.days[6].tasks.attached > live.days[0].tasks.attached, 'tasks ramp up across the week');
  assert.equal(live.series[20].p95, null, 'a window without queries has no latency');
  assert.equal(live.series[20].queries, 0);
  assert.equal(off.enabled, false);
  assert.equal(off.latest, null);
  assert.equal(recallFromWire({ window_ms: 1800000, grafana_dashboard_url: '', bridges: [{ bridge_id: 'x', telemetry_enabled: true, windows: null }] }).bridges[0].updatedAt, null);
});
