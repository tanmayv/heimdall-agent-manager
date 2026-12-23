// Task chain overview token usage (T10; By agent redesigned in REQ-TTU-10):
// normalization of GET /task-chains/{id}/token-usage, the one-line per-agent
// rows (lifetime total and cost, % context for a live agent), the opened
// agent's instances, runs and tool calls, the header's chain total and its 0
// state, and that token_usage_changed on a chain instance refreshes the
// chain's usage.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_task_v2_chain_token_usage_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { fileURLToPath } from 'node:url';

const model = await import('../src/ui/components/taskchain/chainTokenUsageModel.ts');
const view = await import('../src/ui/components/taskchain/ChainTokenUsage.tsx');

const fig = (ctx: number, tool: number, out: number, runs: number) => ({ total_tokens: ctx + out, context_tokens: ctx, est_tool_tokens: tool, output_tokens: out, runs });

const PAYLOAD = {
  chain_id: 'chain_a', has_data: true, instances: 4, instances_with_data: 3, warn_pct: 40, rollover_pct: 70,
  total: fig(530000, 7840, 4920, 5),
  agents: [
    {
      agent_id: 'agt_worker', agent_name: 'Worker', has_data: true, live_instances: 2,
      lifetime: fig(510000, 7800, 4920, 4),
      context: { pct: 85, tokens: 170000, window: 200000, agent_instance_id: 'inst_w1' },
      instances: [
        { agent_instance_id: 'inst_w1', display_name: 'worker #1', runtime_status: 'running', live: true, has_data: true, snapshot_counted: false, lifetime: fig(430000, 7500, 4900, 3), run_count: 3, context_pct: 85, context_tokens: 170000, context_window: 200000, window_source: 'config' },
        { agent_instance_id: 'inst_w2', display_name: 'worker #2', runtime_status: 'stopped', live: false, has_data: true, snapshot_counted: true, lifetime: fig(80000, 300, 20, 1), run_count: 4, context_pct: 25 },
        { agent_instance_id: 'inst_w3', display_name: '', runtime_status: 'idle', live: true, has_data: false, snapshot_counted: false, lifetime: fig(0, 0, 0, 0) },
      ],
    },
    {
      agent_id: 'agt_coord', agent_name: '', has_data: true, live_instances: 0,
      lifetime: fig(20000, 40, 0, 1),
      instances: [{ agent_instance_id: 'inst_c1', display_name: 'coord', runtime_status: 'stopped', live: false, has_data: true, snapshot_counted: false, lifetime: fig(20000, 40, 0, 1), run_count: 1 }],
    },
  ],
};

async function render(element: any): Promise<string> {
  const React = await import('react');
  const { renderToStaticMarkup } = await import('react-dom/server');
  return renderToStaticMarkup(React.createElement(React.Fragment, null, element));
}

/** The By agent list (every agent opened), as the Progress panel renders it. */
async function agents(usage: any): Promise<string> {
  const React = await import('react');
  return render(React.createElement(view.ChainTokenUsageAgentsView, { usage, defaultOpen: usage.agents.map((a: any) => a.agentId || a.name) }));
}

/** The header figure of the panel's Token usage row. */
async function header(usage: any): Promise<string> {
  const React = await import('react');
  return render(React.createElement(view.ChainTokenUsageFigure, { data: { usage, byTask: null, loading: false, error: false, retry: () => {} } }));
}

test('normalizes the payload (and its {data} envelope); per-agent and per-instance figures', () => {
  const u = model.normalizeChainTokenUsage(PAYLOAD)!;
  assert.ok(u.hasData);
  assert.equal(u.agents.length, 2);
  // PAYLOAD is an older hub's (no `consumed`): context + output, every run legacy.
  assert.deepEqual(u.total, {
    totalTokens: 534920, contextTokens: 530000, estToolTokens: 7840, outputTokens: 4920, toolCalls: null, runs: 5,
    consumed: null, costUsd: null, costSource: 'none', pricedAll: true, partial: true, consumptionRuns: 0, legacyRuns: 5,
  });
  const w = u.agents[0];
  assert.equal(w.name, 'Worker');
  assert.equal(w.context!.pct, 85);
  assert.equal(w.context!.tone, 'danger');
  assert.equal(w.context!.instanceId, 'inst_w1');
  assert.equal(w.instances[0].context!.tone, 'danger');
  // A stopped instance never shows a "current" context %, even if one is sent.
  assert.equal(w.instances[1].context, null);
  assert.equal(w.instances[2].hasData, false);
  // Unnamed agent falls back to its id; no live instance -> no context.
  assert.equal(u.agents[1].name, 'agt_coord');
  assert.equal(u.agents[1].context, null);
  assert.equal(model.shareOfTotal(w.lifetime, u.total), 96);
  assert.deepEqual(model.normalizeChainTokenUsage({ data: PAYLOAD }), u);
});

test('missing / malformed data yields the 0 header (nothing to open), never a crash', async () => {
  for (const raw of [undefined, null, 'x', [], {}, { has_data: false, agents: [] }, { has_data: true, agents: [{ agent_id: 'a', has_data: false, instances: [] }] }]) {
    const u = model.normalizeChainTokenUsage(raw);
    assert.ok(!u || !u.hasData, JSON.stringify(raw));
    assert.match(await header(u), /data-debug-id="chain-token-usage-empty"[^>]*>0</);
    assert.equal(view.chainTokenUsageOpenable({ usage: u, loading: false, error: false }), false);
    assert.equal(await render(view.ChainTokenUsageGroupedView({ usage: u, byTask: null, grouping: 'task', onGroupingChange: () => {} })), '');
  }
  // Partial figures default to 0, total derived from context + output.
  const none = { consumed: null, costUsd: null, costSource: 'none', pricedAll: true, partial: false, consumptionRuns: 0, legacyRuns: 0 };
  assert.deepEqual(model.normalizeFigures({ context_tokens: 10, output_tokens: 5 }), { totalTokens: 15, contextTokens: 10, estToolTokens: 0, outputTokens: 5, toolCalls: null, runs: 0, ...none });
  assert.deepEqual(model.normalizeFigures({ context_tokens: -3, runs: 'x', tool_calls: -1 }), { totalTokens: 0, contextTokens: 0, estToolTokens: 0, outputTokens: 0, toolCalls: null, runs: 0, ...none });
});

test('renders one-line agent rows (lifetime, % context of a live agent), opened instance rows; the chain total is the header', async () => {
  const usage = model.normalizeChainTokenUsage(PAYLOAD);
  const html = await agents(usage);
  assert.match(html, /data-debug-id="chain-token-usage-agents"/);
  assert.match(html, /data-debug-id="chain-token-usage-agent-agt_worker"/);
  assert.match(html, /data-debug-id="chain-token-usage-agent-agt_worker-figure"[^>]*><span class="font-medium text-primary">514K</);
  // 85% with the 40/70 thresholds: danger.
  assert.match(html, /data-debug-id="chain-token-usage-agent-context-agt_worker" data-context-tone="danger"[^>]*>85% context</);
  assert.doesNotMatch(html, /agent-context-agt_coord/, 'no live instance: no context');
  assert.doesNotMatch(html, /% of chain|Chain total|warn 40%|Context now|Consumed/);
  assert.match(html, /data-debug-id="chain-token-usage-instance-inst_w1"/);
  assert.match(html, /data-debug-id="chain-token-usage-instance-inst_w3"/);
  assert.match(await header(usage), /data-debug-id="chain-token-usage-total"[^>]*><span class="font-medium text-primary">534K</);
});

test('token usage lives in the chain panel beside the conversation, not the ticket board; token_usage_changed refreshes the chain usage tag', () => {
  const read = (rel: string) => fs.readFileSync(fileURLToPath(new URL(rel, import.meta.url)), 'utf8');
  const panel = read('../src/ui/components/chat/ChainSidePanel.tsx');
  assert.match(panel, /data-debug-id="chain-side-panel-token-usage-toggle"/);
  assert.match(panel, /<ChainTokenUsageSection\s+data=\{tokenUsage\}/);
  assert.doesNotMatch(read('../src/ui/components/taskchain/TaskChainOverview.tsx'), /ChainTokenUsage|footerSlot/);
  assert.doesNotMatch(read('../src/ui/components/tasks/TicketBoardView.tsx'), /footerSlot|ChainTokenUsage/);
  const ws = read('../src/ui/api/wsInvalidation.ts');
  // T14: paced per viewed chain (chainTokenUsageRefresh.ts), not one refetch per event.
  assert.match(ws, /tokenChanged \|\| change === 'created'[\s\S]{0,200}requestChainTokenUsageRefresh\(tokenChainId[\s\S]{0,120}type: 'ChainTokenUsage', id \}/);
  assert.match(read('../src/ui/api/endpoints/taskChains.ts'), /\/task-chains\/\$\{encodeURIComponent\(chainId\)\}\/token-usage/);
});

test('chain rows: waiting / unavailable(provider) come from LIVE instances only', async () => {
  const inst = (id: string, live: boolean, extra: Record<string, unknown>) => ({
    agent_instance_id: id, display_name: id, runtime_status: live ? 'running' : 'stopped', live, has_data: true,
    snapshot_counted: false, lifetime: fig(1000, 10, 10, 1), ...extra,
  });
  const agent = (id: string, instances: any[]) => ({ agent_id: id, agent_name: id, has_data: true, live_instances: instances.filter((i) => i.live).length, lifetime: fig(1000, 10, 10, 1), instances });
  const payload = {
    has_data: true, total: fig(1000, 10, 10, 1),
    agents: [
      agent('a_wait', [inst('w1', true, { provider: 'claude', usage_supported: true })]),
      agent('a_off', [inst('o1', true, { provider: 'antigravity', usage_supported: false })]),
      // stopped supported instance must not hide the live unsupported one
      agent('a_mixed1', [inst('m1', false, { provider: 'claude', usage_supported: true }), inst('m2', true, { provider: 'antigravity', usage_supported: false })]),
      // stopped unsupported + live unknown => unknown (dash), not unavailable
      agent('a_mixed2', [inst('n1', false, { provider: 'antigravity', usage_supported: false }), inst('n2', true, { provider: 'claude' })]),
      agent('a_stopped', [inst('s1', false, { provider: 'antigravity', usage_supported: false })]),
    ],
  };
  const u = model.normalizeChainTokenUsage(payload)!;
  const cap = Object.fromEntries(u.agents.map((a: any) => [a.agentId, a.contextCapability]));
  assert.deepEqual(cap, { a_wait: 'waiting', a_off: 'unsupported', a_mixed1: 'unsupported', a_mixed2: 'unknown', a_stopped: 'none' });
  assert.deepEqual(u.agents.find((a: any) => a.agentId === 'a_mixed1')!.unsupportedProviders, ['antigravity']);

  // REQ-TTU-10: the row shows % context only for a live agent with a figure;
  // waiting, unavailable and unknown agents show nothing beside the name.
  const html = await agents(u);
  assert.doesNotMatch(html, /chain-token-usage-agent-context-|data-context-state|n\/a/);
  for (const id of ['a_wait', 'a_off', 'a_mixed1', 'a_mixed2', 'a_stopped']) assert.match(html, new RegExp(`data-debug-id="chain-token-usage-agent-${id}"`));
});

test('contexts use their own snapshot thresholds, not the first/historical pair', () => {
  const inst = (id: string, live: boolean, th: [number, number] | null) => ({
    agent_instance_id: id, display_name: id, runtime_status: live ? 'running' : 'stopped', live, has_data: true,
    snapshot_counted: false, lifetime: fig(1000, 10, 10, 1), ...(live ? { context_pct: 75, context_tokens: 150000, context_window: 200000 } : {}),
    ...(th ? { warn_pct: th[0], rollover_pct: th[1] } : {}),
  });
  const payload = {
    has_data: true, warn_pct: 40, rollover_pct: 70, total: fig(1000, 10, 10, 1),
    agents: [
      { agent_id: 'a1', agent_name: 'a1', has_data: true, live_instances: 1, lifetime: fig(1, 1, 1, 1),
        context: { pct: 75, tokens: 150000, window: 200000, agent_instance_id: 'live', warn_pct: 60, rollover_pct: 80 },
        instances: [inst('old', false, [40, 70]), inst('live', true, [60, 80])] },
      // no per-row pair -> summary pair (40/70) applies: 75% is danger
      { agent_id: 'a2', agent_name: 'a2', has_data: true, live_instances: 1, lifetime: fig(1, 1, 1, 1),
        context: { pct: 75, tokens: 150000, window: 200000, agent_instance_id: 'x' }, instances: [inst('x', true, null)] },
    ],
  };
  const u = model.normalizeChainTokenUsage(payload)!;
  assert.equal(u.agents[0].context!.tone, 'warning');
  assert.equal(u.agents[0].instances[1].context!.tone, 'warning');
  assert.equal(u.agents[1].context!.tone, 'danger');
});

test('chain context carries estimate provenance and effective tokens', async () => {
  const fig0 = fig(1000, 10, 10, 1);
  const payload = {
    has_data: true, total: fig0,
    agents: [{
      agent_id: 'a1', agent_name: 'a1', has_data: true, live_instances: 1, lifetime: fig0,
      context: { pct: 75, tokens: 150000, window: 200000, context_source: 'estimate', agent_instance_id: 'e1' },
      instances: [{ agent_instance_id: 'e1', display_name: 'e1', runtime_status: 'running', live: true, has_data: true, snapshot_counted: false, lifetime: fig0,
        usage_supported: false, context_pct: 75, context_source: 'estimate', estimated_context_tokens: 150000, context_window: 200000 }],
    }],
  };
  const u = model.normalizeChainTokenUsage(payload)!;
  assert.equal(u.agents[0].context!.isEstimate, true);
  assert.equal(u.agents[0].context!.tokens, 150000);
  assert.equal(u.agents[0].instances[0].context!.isEstimate, true);
  assert.equal(u.agents[0].instances[0].context!.tokens, 150000);
  const html = await agents(u);
  assert.match(html, />~75% context</);
  assert.match(html, /estimated from tool traffic/);
  assert.match(html, /~150K/);
});

// REQ-TTU-10: the panel's Token usage row shows the chain total while closed,
// so the panel reads the chain's usage whenever it is mounted. Hidden panes stay
// mounted (PaneVisibilityProvider), so the viewer registration
// (retainChainTokenUsageView) follows the pane's visibility: a hidden pane has
// no viewer (token events cause no refetch) and showing it again catches up via
// the stale-on-show refetch. The opened list mounts only while the row is open.
// Source-level check, like the sibling relocation test.
test('chain panel reads the total while closed; its viewer follows pane visibility; the list mounts only while open', () => {
  const panel = fs.readFileSync(fileURLToPath(new URL('../src/ui/components/chat/ChainSidePanel.tsx', import.meta.url)), 'utf8');
  assert.match(panel, /const tokenUsage = useChainTokenUsage\(chainId, usePaneVisible\(\)\);/);
  assert.match(panel, /const tokensOpen = showTokens && tokensOpenable;/);
  assert.match(panel, /\{tokensOpen \? \([\s\S]{0,200}<ChainTokenUsageSection\s+data=\{tokenUsage\}/);
  // The figure is in the row in both forms (button when it opens, plain row when loading, failed or 0).
  assert.equal((panel.match(/<ChainTokenUsageFigure data=\{tokenUsage\} \/>/g) || []).length, 2);
  assert.match(panel, /\{tokensOpenable \? \(\s*<button[\s\S]{0,120}aria-expanded=\{tokensOpen\}/);
  const section = fs.readFileSync(fileURLToPath(new URL('../src/ui/components/taskchain/ChainTokenUsage.tsx', import.meta.url)), 'utf8');
  assert.match(section, /if \(!chainId \|\| !viewing\) return undefined;\s*const view = retainChainTokenUsageView\(chainId\);\s*if \(view\.stale && !fetchingRef\.current\) refetch\(\);\s*return view\.release;\s*\}, \[chainId, viewing\]\);/);
});


// Consumption (token usage accuracy chain, T6 / REQ-USE-7): the hub's Figures
// carry consumed{...}, cost_usd, cost_source, priced_all, partial,
// consumption_runs and legacy_runs. total_tokens is consumption plus the legacy
// context + output of runs without it.
const cfig = (c: { input: number; cache_read: number; cache_write: number; output: number; reasoning?: number }, o: {
  cost?: number; source?: string; priced?: boolean; runs?: number; consumptionRuns?: number; legacyRuns?: number; legacyTokens?: number;
} = {}) => {
  const runs = o.runs ?? 1;
  const legacyRuns = o.legacyRuns ?? 0;
  return {
    total_tokens: c.input + c.cache_read + c.cache_write + c.output + (o.legacyTokens ?? 0),
    context_tokens: 90000, est_tool_tokens: 400, output_tokens: c.output, runs,
    consumed: { reasoning: 0, ...c },
    cost_usd: o.cost ?? 0, cost_source: o.source ?? 'none', priced_all: o.priced ?? true,
    partial: legacyRuns > 0, consumption_runs: o.consumptionRuns ?? runs - legacyRuns, legacy_runs: legacyRuns,
  };
};

function consumptionPayload() {
  const worker = cfig({ input: 12000, cache_read: 800000, cache_write: 60000, output: 9000, reasoning: 2000 }, { cost: 1.234567, source: 'estimate', runs: 3, legacyRuns: 1, legacyTokens: 50000 });
  const coord = cfig({ input: 1000, cache_read: 20000, cache_write: 4000, output: 500 }, { cost: 0.5, source: 'reported', runs: 1 });
  const old = { total_tokens: 30000, context_tokens: 28000, est_tool_tokens: 10, output_tokens: 2000, runs: 2, consumed: { input: 0, cache_read: 0, cache_write: 0, output: 0, reasoning: 0 }, cost_usd: 0, cost_source: 'none', priced_all: true, partial: true, consumption_runs: 0, legacy_runs: 2 };
  const total = cfig({ input: 13000, cache_read: 820000, cache_write: 64000, output: 9500, reasoning: 2000 }, { cost: 1.734567, source: 'mixed', priced: false, runs: 6, legacyRuns: 3, legacyTokens: 80000 });
  const inst = (id: string, lifetime: any) => ({ agent_instance_id: id, display_name: id, runtime_status: 'stopped', live: false, has_data: true, snapshot_counted: true, lifetime });
  return {
    chain_id: 'chain_c', has_data: true, warn_pct: 40, rollover_pct: 70, total,
    agents: [
      { agent_id: 'agt_w', agent_name: 'Worker', has_data: true, live_instances: 0, lifetime: worker, instances: [inst('i_w', worker)] },
      { agent_id: 'agt_c', agent_name: 'Coord', has_data: true, live_instances: 0, lifetime: coord, instances: [inst('i_c', coord)] },
      { agent_id: 'agt_o', agent_name: 'Old', has_data: true, live_instances: 0, lifetime: old, instances: [inst('i_o', old)] },
    ],
  };
}

test('consumption figures: consumed channels, cost and its source, partial/legacy run counts', () => {
  const u = model.normalizeChainTokenUsage(consumptionPayload())!;
  const w = u.agents[0].lifetime;
  assert.deepEqual(w.consumed, { input: 12000, cacheRead: 800000, cacheWrite: 60000, output: 9000, reasoning: 2000, total: 881000 });
  assert.equal(w.totalTokens, 931000, 'total = consumption + legacy context/output of the older run');
  assert.equal(w.costUsd, 1.234567);
  assert.equal(w.costSource, 'estimate');
  assert.equal(w.partial, true);
  assert.deepEqual([w.consumptionRuns, w.legacyRuns], [2, 1]);
  const c = u.agents[1].lifetime;
  assert.deepEqual([c.costSource, c.partial, c.legacyRuns], ['reported', false, 0]);
  // A hub that stored no consumption for any run: consumed is zeros, no cost, legacy.
  const o = u.agents[2].lifetime;
  assert.deepEqual([o.costUsd, o.costSource, o.consumptionRuns, o.legacyRuns, o.totalTokens], [null, 'none', 0, 2, 30000]);
  assert.equal(u.total.pricedAll, false);
  assert.equal(u.total.costSource, 'mixed');
  // Context-now figures are untouched by consumption.
  assert.equal(w.contextTokens, 90000);
});

test('consumption fields degrade gracefully when missing or malformed', () => {
  const base = cfig({ input: 10, cache_read: 20, cache_write: 30, output: 40, reasoning: 99 }, { cost: 0.01, source: 'estimate' });
  // reasoning is a subset of output: clamped.
  assert.equal(model.normalizeFigures(base).consumed!.reasoning, 40);
  for (const bad of [-1, 'x', null, Number.NaN]) {
    assert.equal(model.normalizeFigures({ ...base, cost_usd: bad }).costUsd, null, String(bad));
  }
  const unknownSource = model.normalizeFigures({ ...base, cost_source: 'guess' });
  assert.deepEqual([unknownSource.costSource, unknownSource.costUsd], ['none', null]);
  // consumed without its required input/output = an older hub: legacy fallback.
  const broken = model.normalizeFigures({ ...base, consumed: { cache_read: 5 } });
  assert.deepEqual([broken.consumed, broken.totalTokens, broken.legacyRuns, broken.partial], [null, 100, 1, true]);
  // Absent run counts are derived; absent partial follows legacy_runs.
  const derived = model.normalizeFigures({ total_tokens: 5, runs: 3, consumed: { input: 1, output: 4 }, consumption_runs: 2 });
  assert.deepEqual([derived.legacyRuns, derived.partial, derived.pricedAll, derived.consumed!.cacheRead], [1, true, true, 0]);
});

test('renders consumed totals: ~$ estimate vs provider $, "at least" when some tokens had no price, one legacy note', async () => {
  const usage = model.normalizeChainTokenUsage(consumptionPayload());
  const html = await agents(usage);
  // The header: the chain total; mixed cost with unpriced tokens is a lower bound.
  const head = await header(usage);
  assert.match(head, /data-debug-id="chain-token-usage-total"[^>]*><span class="font-medium text-primary">986K</);
  assert.match(head, /data-debug-id="chain-token-usage-total-cost" title="Cost partly reported by the provider, partly estimated from the pricing table; at least this much[^"]*"[^>]*> · at least ~\$1\.73</);
  // Estimate vs provider-reported per agent; no cost without a cost source.
  assert.match(html, /data-debug-id="chain-token-usage-agent-agt_w-figure-cost" title="Estimated cost from the pricing table"[^>]*> · ~\$1\.23</);
  assert.match(html, /data-debug-id="chain-token-usage-agent-agt_c-figure-cost" title="Cost reported by the provider"[^>]*> · \$0\.50</);
  assert.doesNotMatch(html, /chain-token-usage-agent-agt_o-figure-cost/, 'no cost without a cost source');
  // REQ-TTU-10: no chain total block, channel totals, badges or paragraph; legacy runs are one muted line.
  assert.doesNotMatch(html, /breakdown|legacy-remainder|data-consumption-basis|Consumed = /);
  const grouped = await render(view.ChainTokenUsageGroupedView({ usage, byTask: null, grouping: 'agent', onGroupingChange: () => {} }));
  assert.match(grouped, /data-debug-id="chain-token-usage-note"[^>]*>Some runs come from older bridges that report context \+ output instead of consumption, with no cost\.</);
  // Tooltip explains the legacy remainder.
  assert.match(view.figuresTitle(model.normalizeChainTokenUsage(consumptionPayload())!.agents[0].lifetime), /931,000 tokens consumed = input 12K · cache read 800K · cache write 60K · output 9K \(reasoning 2K\) \+ legacy 50K \(context \+ output of 1 older run\) · ~\$1\.23: Estimated cost/);
});

test('an older hub (no consumed) shows the legacy figure with no cost, the legacy note and the legacy tooltip', async () => {
  const usage = model.normalizeChainTokenUsage(PAYLOAD);
  assert.match(await header(usage), /data-debug-id="chain-token-usage-total"[^>]*><span class="font-medium text-primary">534K<\/span><\/span>$/, 'tokens only: no cost known');
  const html = await render(view.ChainTokenUsageGroupedView({ usage, byTask: null, grouping: 'task', onGroupingChange: () => {} }));
  assert.match(html, /data-debug-id="chain-token-usage-note"/);
  assert.doesNotMatch(html, /figure-cost/);
  assert.match(view.figuresTitle(usage!.total), /legacy figure, not consumption/);
});

test('a new hub whose runs are all legacy (consumption_runs 0) shows the legacy note, not an all-zero breakdown', async () => {
  const old = { total_tokens: 30000, context_tokens: 28000, est_tool_tokens: 10, output_tokens: 2000, runs: 2, consumed: { input: 0, cache_read: 0, cache_write: 0, output: 0, reasoning: 0 }, cost_usd: 0, cost_source: 'none', priced_all: true, partial: true, consumption_runs: 0, legacy_runs: 2 };
  const payload = { has_data: true, total: old, agents: [{ agent_id: 'a', agent_name: 'a', has_data: true, live_instances: 0, lifetime: old, instances: [] }] };
  const html = await render(view.ChainTokenUsageGroupedView({ usage: model.normalizeChainTokenUsage(payload), byTask: null, grouping: 'agent', onGroupingChange: () => {} }));
  assert.doesNotMatch(html, /breakdown|Cache read/);
  assert.match(html, /data-debug-id="chain-token-usage-note"/);
});

test('tool calls: the opened agent line and the tooltips; absent from an older hub', async () => {
  const withCalls = (f: Record<string, unknown>, calls: number) => ({ ...f, tool_calls: calls });
  const payload = {
    ...PAYLOAD,
    total: withCalls(PAYLOAD.total, 1234),
    agents: PAYLOAD.agents.map((a, i) => ({ ...a, lifetime: withCalls(a.lifetime, i === 0 ? 1233 : 1) })),
  };
  const u = model.normalizeChainTokenUsage(payload)!;
  assert.equal(u.total.toolCalls, 1234);
  assert.equal(u.agents[1].lifetime.toolCalls, 1);
  assert.equal(model.normalizeFigures({ tool_calls: 0 }).toolCalls, 0);
  const html = await agents(u);
  assert.match(html, /data-debug-id="chain-token-usage-agent-activity-agt_worker"[^>]*>3 instances · 2 live · 4 runs · 1,233 tool calls</);
  assert.match(html, /data-debug-id="chain-token-usage-agent-activity-agt_coord"[^>]*>1 instance · 1 run · 1 tool call</);
  assert.match(view.figuresTitle(u.total), / · 1,234 tool calls · ~7,840 est\. tool tokens · 5 runs$/);
  // An older hub sends no tool_calls: no count is invented.
  const old = await agents(model.normalizeChainTokenUsage(PAYLOAD));
  assert.match(old, /data-debug-id="chain-token-usage-agent-activity-agt_worker"[^>]*>3 instances · 2 live · 4 runs</);
  assert.doesNotMatch(old, /tool call/);
  assert.doesNotMatch(view.figuresTitle(model.normalizeChainTokenUsage(PAYLOAD)!.total), /tool call/);
});
