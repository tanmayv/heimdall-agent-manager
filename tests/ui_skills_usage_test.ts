// Skill usage in the web UI (docs/plans/skills-catalog-and-usage.md §5.3, §6.2,
// §6.3, §6.6; ticket T9): data shaping for the daily bars, the agent and provider
// tables and the list line; provider quality labels taken from API data (never
// decided in the UI, REQ-SKILL-7); per-bridge delivery flags; the agent view's merge
// of effective and memory skills; a static SVG render; and the Usage tab under JSDOM
// with its empty and "not tracked" states.
//
// The store is created BEFORE the JSDOM window (RTK captures requestAnimationFrame at
// store creation; see MEMORY "Avoid RTK batching callbacks on disposed JSDOM windows").
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_skills_usage_test.ts

import { REPO_ROOT, makeVaultStore } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { Provider } from 'react-redux';

const usage = await import(`${REPO_ROOT}/src/ui/components/skills/skillUsage.ts`);
const agentSkills = await import(`${REPO_ROOT}/src/ui/components/skills/agentSkills.ts`);
const { normalizeSkillUsageReport } = await import(`${REPO_ROOT}/src/ui/api/endpoints/skills.ts`);
const { SkillUsageChart, SkillSparkline } = await import(`${REPO_ROOT}/src/ui/components/skills/SkillUsageChart.tsx`);

const NOW = Date.parse('2026-12-21T15:00:00Z');

function report(groupBy: string, rows: { key: string; loads: number; skill_kind?: string; skill_ref?: string }[], quality: any[] = []) {
  return normalizeSkillUsageReport({ group_by: groupBy, source: 'daily', rows, quality });
}

const API_QUALITY = [
  { provider: 'claude', transport: 'pty', quality: 'exact' },
  { provider: 'claude', transport: 'acp', quality: 'best_effort' },
  { provider: 'codex', transport: 'pty', quality: 'best_effort' },
  { provider: 'pi', transport: 'pty', quality: 'not_tracked' },
];

/* ------------------------------------------------------------------ *
 * Data shaping
 * ------------------------------------------------------------------ */

test('range and daily series: UTC days oldest first, zero-filled', () => {
  const range = usage.usageRange(7, NOW);
  assert.deepEqual(range.days, ['2026-12-15', '2026-12-16', '2026-12-17', '2026-12-18', '2026-12-19', '2026-12-20', '2026-12-21']);
  assert.equal(range.from, '2026-12-15');
  assert.equal(range.to, '2026-12-21');
  const series = usage.dailyUsageSeries(report('day', [{ key: '2026-12-17', loads: 3 }, { key: '2026-12-21', loads: 1 }, { key: '2026-11-01', loads: 9 }]).rows, range.days);
  assert.deepEqual(series.map((d: any) => d.loads), [0, 0, 3, 0, 0, 0, 1]);
  assert.equal(usage.totalLoads(series), 4);
  assert.equal(usage.isUsageRange('30'), true);
  assert.equal(usage.isUsageRange(14), false);
});

test('bars and sparkline geometry', () => {
  const bars = usage.usageBars([{ day: 'a', loads: 2 }, { day: 'b', loads: 0 }, { day: 'c', loads: 4 }], 100, 40, 2);
  assert.equal(bars.length, 3);
  assert.equal(bars[2].height, 40, 'the busiest day is full height');
  assert.equal(bars[0].height, 20);
  assert.equal(bars[1].height, 0);
  assert.ok(Math.abs(bars[0].width - 32) < 1e-9);
  assert.equal(usage.sparklinePoints([0, 2, 4], 10, 10, 1), '1,9 5,5 9,1');
  assert.equal(usage.sparklinePoints([0, 0], 10, 10, 1), '1,9 9,9', 'flat line when nothing was loaded');
  assert.equal(usage.sparklinePoints([], 10, 10), '');
});

test('provider quality labels come from the API rows, not from the UI', () => {
  assert.deepEqual(usage.providerQuality('codex', API_QUALITY), { quality: 'best_effort', label: 'Best-effort' });
  assert.deepEqual(usage.providerQuality('pi', API_QUALITY), { quality: 'not_tracked', label: 'Not tracked' });
  assert.deepEqual(usage.providerQuality('claude', API_QUALITY), { quality: 'exact', label: 'Exact (terminal), Best-effort (ACP)' });
  assert.deepEqual(usage.providerQuality('mystery', API_QUALITY), { quality: '', label: 'Unknown' });
  // The same provider reads differently when the API says something else.
  const changed = [{ provider: 'codex', transport: 'pty', quality: 'exact' }];
  assert.equal(usage.providerQuality('codex', changed).label, 'Exact');

  const rows = usage.providerUsageRows(report('provider', [{ key: 'codex', loads: 2 }, { key: 'claude', loads: 7 }, { key: 'pi', loads: 0 }], API_QUALITY));
  assert.deepEqual(rows.map((r: any) => [r.provider, r.loads, r.qualityLabel]), [
    ['claude', 7, 'Exact (terminal), Best-effort (ACP)'],
    ['codex', 2, 'Best-effort'],
    ['pi', 0, 'Not tracked'],
  ]);
  assert.deepEqual(usage.notTrackedProviders(API_QUALITY), ['pi']);
});

test('normalising a report keeps only quality rows with a known value', () => {
  const r = normalizeSkillUsageReport({
    group_by: 'provider', source: 'events',
    rows: [{ key: 'claude', loads: '3' }],
    quality: [{ provider: 'claude', transport: 'pty', quality: 'exact' }, { provider: 'x', transport: 'pty', quality: 'great' }],
  });
  assert.equal(r.source, 'events');
  assert.equal(r.rows[0].loads, 3);
  assert.deepEqual(r.quality.map((q: any) => q.provider), ['claude']);
});

test('agent rows, events and the list line', () => {
  const rows = usage.agentUsageRows(report('agent', [{ key: 'agt_a', loads: 2 }, { key: 'agt_b', loads: 5 }, { key: '', loads: 1 }]), (id: string) => (id === 'agt_b' ? 'Reviewer' : ''));
  assert.deepEqual(rows.map((r: any) => [r.name, r.loads]), [['Reviewer', 5], ['agt_a', 2], ['Unknown agent', 1]]);
  assert.deepEqual(usage.sortUsageEvents([{ seq: 1 }, { seq: 3 }, { seq: 2 }] as any).map((e: any) => e.seq), [3, 2, 1]);
  assert.equal(usage.signalLabel('file_read'), 'Read SKILL.md');
  assert.equal(usage.skillUsageLine(0, ''), 'Not used in 30 days');
  assert.equal(usage.skillUsageLine(1, '2026-12-21T09:00:00Z', NOW), 'Used once in 30 days · last used today');
  assert.equal(usage.skillUsageLine(12, '2026-12-19T09:00:00Z', NOW), 'Used 12 times in 30 days · last used 2 days ago');
  assert.equal(usage.skillUsageLine(0, '2026-10-01T09:00:00Z', NOW), 'Not used in 30 days · last used 1 Oct 2026');
  const bySkill = report('skill', [{ key: 'pdf-tools', loads: 3 }, { key: 'idle', loads: 0 }]);
  assert.deepEqual([...usage.slugsWithLoads(bySkill)], ['pdf-tools']);
  assert.deepEqual(usage.usageProviderOptions(report('provider', [{ key: 'opencode', loads: 1 }], API_QUALITY)), ['claude', 'codex', 'opencode', 'pi']);
});

test('per-bridge delivery flags: needs update, not delivered, waiting and delivered', () => {
  const installs = [{ install_id: 'i', updated_at: '2026-12-21T10:00:00Z' }] as any;
  const views = usage.deliveryViews([
    { bridge_id: 'brg_old', bridge_label: 'Old box', delivered: 0, skipped: 0, revision: 0, last_reported_at: '', reason: '', needs_update: true },
    { bridge_id: 'brg_lock', bridge_label: '', delivered: 1, skipped: 2, revision: 3, last_reported_at: '2026-12-21T11:00:00Z', reason: 'vault_locked', needs_update: false },
    { bridge_id: 'brg_stale', bridge_label: 'Stale', delivered: 0, skipped: 1, revision: 0, last_reported_at: '2026-12-21T09:00:00Z', reason: 'limit', needs_update: false },
    { bridge_id: 'brg_ok', bridge_label: 'Mac', delivered: 2, skipped: 0, revision: 4, last_reported_at: '2026-12-21T11:00:00Z', reason: '', needs_update: false },
  ], installs);
  assert.deepEqual(views.map((v: any) => [v.name, v.flag]), [['Old box', 'needs_update'], ['brg_lock', 'not_delivered'], ['Stale', 'waiting'], ['Mac', 'delivered']]);
  assert.equal(views[1].text, 'Not delivered: vault locked. Delivered to 1 other agent.');
  assert.match(views[2].text, /over the limit/);
  assert.equal(views[3].text, 'Delivered to 2 agents, revision 4.');
});

test('agent view merges effective skills with the memory skills the route leaves out', () => {
  const effective = {
    agent_id: 'agt_a', template_id: 'tmpl_worker', project_id: '',
    skills: [
      { slug: 'agent-memory', skill_id: '', source: 'builtin', revision: 0, blob_hash: '', delivered: true, install: {} },
      { slug: 'pdf-tools', skill_id: 'skl_1', source: 'user', revision: 2, blob_hash: 'h', delivered: true, install: { scope_kind: 'template', scope_id: 'tmpl_worker' } },
      { slug: 'noisy', skill_id: 'skl_2', source: 'imported', revision: 1, blob_hash: 'h', delivered: false, install: { scope_kind: 'agent', scope_id: 'agt_a' } },
    ],
  } as any;
  const memories = [
    { memoryId: 'mem_all01', agentIds: [], projectIds: [], templateIds: [], bridgeIds: [] },
    { memoryId: 'mem_other', agentIds: ['agt_b'], projectIds: [], templateIds: [], bridgeIds: [] },
    { memoryId: 'mem_tmpl', agentIds: [], projectIds: [], templateIds: ['tmpl_reviewer'], bridgeIds: [] },
    { memoryId: 'mem_proj', agentIds: ['agt_a'], projectIds: ['prj_1'], templateIds: [], bridgeIds: ['brg_1'] },
    { memoryId: 'mem_pending', status: 'pending', agentIds: [], projectIds: [], templateIds: [], bridgeIds: [] },
  ];
  const loads = agentSkills.loadsBySlug(report('skill', [{ key: 'pdf-tools', loads: 4 }, { key: 'mem-all01', loads: 1 }, { key: 'agent-memory', loads: 2 }]));
  const names = (kind: string, id: string) => (kind === 'template' && id === 'tmpl_worker' ? 'worker' : kind === 'project' && id === 'prj_1' ? 'heimdall' : '');
  const rows = agentSkills.agentSkillRows(effective, memories, loads, 'agt_a', 'tmpl_worker', names);
  assert.deepEqual(rows.map((r: any) => [r.slug, r.state, r.loads30d]), [
    ['mem-all01', 'delivered', 1],
    ['mem-proj', 'conditional', 0],
    ['noisy', 'excluded', 0],
    ['pdf-tools', 'delivered', 4],
    ['agent-memory', 'delivered', 2],
  ]);
  const byslug = Object.fromEntries(rows.map((r: any) => [r.slug, r]));
  assert.equal(byslug['pdf-tools'].decidedBy, 'Installed for agents using the worker template');
  assert.equal(byslug['noisy'].decidedBy, 'Turned off for agent agt_a');
  assert.equal(byslug['mem-proj'].decidedBy, 'Memory targeting: only in project heimdall and on bridge brg_1');
  assert.equal(byslug['agent-memory'].decidedBy, 'Ships with Heimdall');
  assert.equal(agentSkills.memoryAppliesToAgent(memories[2], 'agt_a', ''), false, 'a template-targeted memory needs the agent to have that template');
});

/* ------------------------------------------------------------------ *
 * Static SVG render
 * ------------------------------------------------------------------ */

test('the daily chart renders one bar per day with loads, and an empty line when none', () => {
  const series = [{ day: '2026-12-19', loads: 0 }, { day: '2026-12-20', loads: 2 }, { day: '2026-12-21', loads: 5 }];
  const html = renderToStaticMarkup(React.createElement(SkillUsageChart, { series, rangeLabel: 'last 3 days' }));
  assert.match(html, /<svg[^>]*role="img"/);
  assert.match(html, /aria-label="Loads per day, last 3 days: [^"]*2 loads[^"]*5 loads/);
  assert.equal((html.match(/data-loads=/g) || []).length, 2, 'days without loads draw no bar');
  assert.equal((html.match(/data-debug-id="skill-usage-chart-day"/g) || []).length, 3);
  // The detail line names the newest day until a bar is hovered (date format per ICU).
  assert.match(html, /data-debug-id="skill-usage-chart-detail"[^>]*>Mon,? 21 Dec: 5 loads</);

  const empty = renderToStaticMarkup(React.createElement(SkillUsageChart, { series: [{ day: '2026-12-21', loads: 0 }], rangeLabel: 'last 7 days' }));
  assert.match(empty, /No loads in the last 7 days\./);
  assert.doesNotMatch(empty, /<svg/);

  const spark = renderToStaticMarkup(React.createElement(SkillSparkline, { values: [0, 1, 3], label: 'pdf-tools: 4 loads', debugId: 'skill-row-sparkline-pdf-tools' }));
  assert.match(spark, /<polyline points="[0-9.,\s]+"/);
  assert.match(spark, /aria-label="pdf-tools: 4 loads"/);
});

/* ------------------------------------------------------------------ *
 * The Usage tab under JSDOM
 * ------------------------------------------------------------------ */

type Reports = Record<string, unknown>;

/** Answers GET /api/v1/skill-usage by group_by and /events with `events`. */
function installUsageFetch(reports: Reports, events: unknown[]): string[] {
  const seen: string[] = [];
  (globalThis as any).fetch = async (input: any) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    seen.push(`${url.pathname}?${url.searchParams.toString()}`);
    let body: unknown = { data: [] };
    if (url.pathname.endsWith('/skill-usage')) body = { data: reports[url.searchParams.get('group_by') || 'day'] };
    else if (url.pathname.endsWith('/skill-usage/events')) body = { data: events, page: { has_more: false, next_cursor: '' } };
    const text = JSON.stringify(body);
    return {
      ok: true, status: 200,
      headers: { get: (h: string) => (h.toLowerCase() === 'content-type' ? 'application/json' : null) },
      text: async () => text, json: async () => JSON.parse(text),
    } as any;
  };
  return seen;
}

async function withDom<T>(fn: () => Promise<T>): Promise<T> {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!doctype html><div id="root"></div>', { url: 'http://localhost/#/skills/pdf-tools?tab=usage', pretendToBeVisual: true });
  const g = globalThis as any;
  const names = ['window', 'document', 'HTMLElement', 'HTMLInputElement', 'Node', 'navigator', 'getComputedStyle', 'requestAnimationFrame', 'cancelAnimationFrame', 'IS_REACT_ACT_ENVIRONMENT', 'matchMedia', 'ResizeObserver', 'localStorage'];
  const previous = new Map(names.map((name) => [name, Object.getOwnPropertyDescriptor(g, name)]));
  const values: Record<string, unknown> = {
    IS_REACT_ACT_ENVIRONMENT: true,
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} }),
    ResizeObserver: class { observe() {} unobserve() {} disconnect() {} },
  };
  for (const name of names) {
    Object.defineProperty(g, name, { configurable: true, writable: true, value: name in values ? values[name] : dom.window[name] });
  }
  dom.window.matchMedia = values.matchMedia;
  try {
    return await fn();
  } finally {
    dom.window.close();
    for (const [name, descriptor] of previous) {
      if (descriptor) Object.defineProperty(g, name, descriptor);
      else delete g[name];
    }
  }
}

async function renderTab(store: any, skill: any) {
  const { SkillUsageTab } = await import(`${REPO_ROOT}/src/ui/components/skills/SkillUsageTab.tsx`);
  const { createRoot } = await import('react-dom/client');
  const root = createRoot((globalThis as any).document.getElementById('root'));
  const nameOf = (kind: string, id: string) => (kind === 'agent' && id === 'agt_a' ? 'Ada' : '');
  await React.act(async () => root.render(React.createElement(Provider, { store, children: React.createElement(SkillUsageTab, { skill, nameOf }) })));
  return root;
}

async function unmount(root: any, store: any) {
  const { heimdallApi } = await import(`${REPO_ROOT}/src/ui/api/heimdallApi.ts`);
  await React.act(async () => root.unmount());
  store.dispatch(heimdallApi.util.resetApiState());
}

async function settle(ready: () => boolean, label: string) {
  for (let i = 0; i < 100; i += 1) {
    if (ready()) return;
    await React.act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
  }
  assert.fail(`timed out waiting for ${label}`);
}

const byId = (id: string) => (globalThis as any).document.querySelector(`[data-debug-id="${id}"]`);
const today = usage.utcDay(Date.now());
const SKILL = { slug: 'pdf-tools', skill_id: 'skl_1', source: 'user', source_ref: '', status: 'active', installs: [], deliveries: [] };

test('Usage tab: bars, agents, providers with API quality, recent events and the not-tracked note', async () => {
  const store = await makeVaultStore();
  await withDom(async () => {
    const seen = installUsageFetch({
      day: { group_by: 'day', source: 'daily', rows: [{ key: today, loads: 3 }], quality: API_QUALITY },
      agent: { group_by: 'agent', source: 'daily', rows: [{ key: 'agt_a', loads: 3 }], quality: API_QUALITY },
      provider: { group_by: 'provider', source: 'daily', rows: [{ key: 'claude', loads: 2 }, { key: 'pi', loads: 1 }], quality: API_QUALITY },
    }, [
      { seq: 7, slug: 'pdf-tools', skill_kind: 'catalog', skill_ref: 'skl_1', agent_id: 'agt_a', chain_id: 'chain_1', task_id: 'task_1', provider: 'claude', signal: 'skill_tool', occurred_at: '2026-12-21T10:00:00Z' },
    ]);
    const root = await renderTab(store, SKILL);
    await settle(() => Boolean(byId('skill-usage-chart')) && Boolean(byId('skill-usage-providers')) && Boolean(byId('skill-usage-event-task-7')), 'usage tab');
    assert.equal(byId('skill-usage-total').textContent, '3 loads in the last 30 days.');
    assert.equal(byId('skill-usage-quality-claude').textContent, 'Exact (terminal), Best-effort (ACP)');
    assert.equal(byId('skill-usage-quality-pi').textContent, 'Not tracked');
    assert.match(byId('skill-usage-not-tracked').textContent, /Not tracked: pi\./);
    assert.equal(byId('skill-usage-agent-agt_a').textContent, 'Ada');
    assert.equal(byId('skill-usage-event-task-7').getAttribute('href'), '#/chains/chain_1/tasks/task_1');
    assert.ok(byId('skill-usage-range'));
    // The range bounds and the skill reach the API.
    assert.ok(seen.some((q) => q.includes('group_by=provider') && q.includes('skill=pdf-tools') && q.includes(`to=${today}`)));
    await unmount(root, store);
  });
});

test('Usage tab: empty state when nothing was loaded, and the converted-skill note', async () => {
  const store = await makeVaultStore();
  await withDom(async () => {
    installUsageFetch({
      day: { group_by: 'day', rows: [], quality: API_QUALITY },
      agent: { group_by: 'agent', rows: [], quality: API_QUALITY },
      provider: { group_by: 'provider', rows: [], quality: API_QUALITY },
    }, []);
    const converted = { ...SKILL, source: 'memory', source_ref: 'mem_18aa' };
    const root = await renderTab(store, converted);
    await settle(() => Boolean(byId('skill-usage-empty')) && Boolean(byId('skill-usage-events-empty')), 'empty usage');
    assert.equal(byId('skill-usage-chart'), null);
    assert.equal(byId('skill-usage-providers'), null);
    assert.ok(byId('skill-usage-converted-note'), 'a converted skill points at its memory history');
    assert.ok(byId('skill-usage-open-memory-history'));
    assert.match(byId('skill-usage-not-tracked').textContent, /pi/);
    await unmount(root, store);
  });
});
