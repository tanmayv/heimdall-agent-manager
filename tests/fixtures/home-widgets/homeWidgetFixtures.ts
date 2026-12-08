import { localDate, summarizeActivity, fleetFromWire, type ActivityData, type ActivityMetric, type ActivityDay, type UptimeData, type FleetBridge, type WidgetLoader, type ActivityWire, type UptimeWire, type FleetWire, type HomeChainPage, type HomeChainDetail, type RecallWire, type RecallRowWire, type TokenUsageWire, type TokenUsageRowWire } from '../../../src/ui/components/home/widgetData';

/** Test-only fixtures: production widgets read /api/v1/me/widgets/* (src/ui/api/endpoints/home.ts). */
/** Deterministic local-day fixture. */
export function mockActivity(metric: ActivityMetric, today = new Date()): ActivityData {
  const end = new Date(today.getFullYear(), today.getMonth(), today.getDate(), 12);
  end.setDate(end.getDate() + 6 - end.getDay());
  const days: ActivityDay[] = Array.from({ length: 371 }, (_, index) => {
    const date = new Date(end);
    date.setDate(date.getDate() - 370 + index);
    return { date: localDate(date), value: 0, future: localDate(date) > localDate(today) };
  });
  const last = days.findIndex((day) => day.date === localDate(today));
  const positive = new Set<number>();
  for (let i = 0; i < 141; i++) positive.add(Math.floor(i * (last - 9) / 141));
  for (let i = last - 6; i <= last; i++) positive.add(i);
  // Keep the fixture's busiest day separate from the current seven-day streak.
  positive.add(last - 9);
  for (const index of positive) days[index].value = 1;
  days[last - 9].value = 17;
  const ordered = [...positive].filter((index) => index !== last - 9);
  let remaining = 834 - days.reduce((sum, day) => sum + day.value, 0);
  for (let i = 0; remaining > 0; i++, remaining--) days[ordered[(i * 43) % ordered.length]].value++;
  if (metric !== 'tasks_completed') {
    const max = metric === 'active_chains' ? 7 : metric === 'agent_instances' ? 12 : 3;
    for (let i = 0; i <= last; i++) days[i].value = days[i].value ? 1 + (i * 5 % max) : 0;
  }
  const max = Math.max(...days.map((day) => day.value));
  const kind = metric === 'tasks_completed' ? 'counter' : 'gauge';
  return { metric, kind, days, levels: [0, max / 4, max / 2, max * 3 / 4, max], summary: summarizeActivity(days, kind) };
}
export const loadMockActivity = async (metric: ActivityMetric, _signal: AbortSignal): Promise<ActivityData> => mockActivity(metric);

export function mockUptime(today = new Date()): UptimeData {
  const bridges = ['riverwood', 'dawnstar', 'kamsharm-mn4988.linkedin.biz'].map((label, index) => ({
    id: `mock-bridge-${index}`, label, online: true, uptimePercent: [99.91, 96.45, 100][index],
    connectedFor: ['4d 3h', '12d 6h', '21d 9h'][index], incidents: [1, 2, 0][index],
    days: Array.from({ length: 30 }, (_, day) => {
      const date = new Date(today); date.setDate(date.getDate() - 29 + day);
      const partial = index === 0 && day === 23 || index === 1 && day === 8;
      const down = index === 1 && day === 16;
      return { date: localDate(date), state: down ? 'down' as const : partial ? 'partial' as const : 'up' as const, downSeconds: down ? 86400 : partial ? (index ? 5616 : 2280) : 0 };
    }),
  }));
  return { connected: 3, total: 3, uptimePercent: 98.79, bridges };
}
export const loadMockUptime: WidgetLoader<UptimeData> = async () => mockUptime();

export const MOCK_PROVIDERS = [
  { id: 'claude', label: 'Claude Code', models: ['claude-opus-5-5', 'claude-sonnet-5-5'] },
  { id: 'codex', label: 'Codex', models: ['gpt-6.1-sol', 'gpt-6.1-terra'] },
];
export const MOCK_AGENTS = ['Worker', 'Reviewer', 'Coordinator', 'Assistant'];

/** Wire fixtures match the spec; all fixture values are isolated in this module. */
export function activityFixture(metric: ActivityMetric, today = new Date()): ActivityWire {
  const data = mockActivity(metric, today);
  return {
    metric, kind: data.kind, tz: Intl.DateTimeFormat().resolvedOptions().timeZone,
    from: data.days[0].date, to: localDate(today), tracking_since: data.days[0].date,
    days: data.days.filter((day) => day.value > 0 && !day.future).map(({ date, value }) => ({ date, value })),
    summary: {
      ...(data.kind === 'counter' ? { total: data.summary.total } : { avg: data.summary.average }),
      best: data.summary.best, active_days: data.summary.activeDays, streak_days: data.summary.streakDays,
    }, levels: data.levels,
  };
}
export function uptimeFixture(today = new Date()): UptimeWire {
  const data = mockUptime(today);
  return {
    tz: Intl.DateTimeFormat().resolvedOptions().timeZone, window_days: 30,
    fleet: { connected: data.connected, total: data.total, uptime_pct: data.uptimePercent },
    bridges: data.bridges.map((bridge) => ({
      bridge_id: bridge.id, label: bridge.label, status: bridge.online ? 'online' : 'offline',
      connected_since: new Date(today.getTime() - ({ '4d 3h': 99, '12d 6h': 294, '21d 9h': 513 }[bridge.connectedFor] || 0) * 3600000).toISOString(),
      uptime_pct: bridge.uptimePercent, incidents: bridge.incidents,
      // Like the Hub, every day in the window is present.
      days: bridge.days.map((day) => ({ date: day.date, down_s: day.downSeconds, state: day.state })),
    })),
  };
}
export function fleetFixture(): FleetWire {
  const bridges: FleetBridge[] = [
    { id: 'mock-bridge-0', label: 'riverwood', os: 'Fedora Atomic', agents: 4, online: true, provider: 'claude', model: 'claude-opus-5-5',
      overrides: [
        { id: 'mock-worker', agent: 'Worker', provider: 'claude', model: 'claude-sonnet-5-5' },
        { id: 'mock-reviewer', agent: 'Reviewer', provider: 'codex', model: 'gpt-6.1-sol' },
      ] },
    { id: 'mock-bridge-1', label: 'dawnstar', os: 'macOS', agents: 2, online: true, provider: 'claude', model: 'claude-opus-5-5', overrides: [] },
    { id: 'mock-bridge-2', label: 'kamsharm-mn4988.linkedin.biz', os: 'macOS', agents: 1, online: true, provider: 'claude', model: 'claude-sonnet-5-5', overrides: [] },
  ];
  return {
    providers: MOCK_PROVIDERS.map((p) => ({ provider: p.id, profile_id: p.id, label: p.label, models: p.models })),
    bridges: bridges.map((bridge) => ({ bridge_id: bridge.id, label: bridge.label, machine_os: bridge.os, status: 'online', agent_count: bridge.agents })),
    defaults: Object.fromEntries(bridges.map((bridge) => [bridge.id, { bridge_id: bridge.id, provider: bridge.provider, model: bridge.model, updated_at: '2026-11-25T00:00:00Z' }])),
    overrides: Object.fromEntries(bridges.map((bridge) => [bridge.id, bridge.overrides.map((item) => ({ bridge_id: bridge.id, agent_id: item.id, provider: item.provider, model: item.model, updated_at: '2026-11-25T00:00:00Z' }))])),
    agents: bridges.map((bridge) => ({ bridge_id: bridge.id, agents: MOCK_AGENTS.slice(0, bridge.agents).map((name) => ({ agent_id: name === 'Worker' ? 'mock-worker' : name === 'Reviewer' ? 'mock-reviewer' : 'mock-' + name.toLowerCase(), name })) })),
  };
}
export function chainsFixture(page: number): HomeChainPage {
  const titles = ['Static HTML bundle artifacts', 'Release local binaries', 'Trail detail screen polish', 'Bridge supervisor updates', 'Ninjy bot notification wiring', 'Review task scheduling', 'Fleet management polish'];
  const now = Date.now();
  return {
    total: titles.length, next_cursor: page < 2 ? String(page + 1) : '',
    chains: titles.slice(page * 3, page * 3 + 3).map((title, offset) => {
      const index = page * 3 + offset;
      return {
        chain_id: 'mock-chain-' + index, title, status: 'active', user_validation_count: index === 1 ? 1 : 0,
        project_name: index === 2 ? 'five-trails-ios' : 'heimdall-agent-manager',
        updated_at: new Date(now - [0, 18, 60, 120, 180, 240, 300][index] * 60000).toISOString(),
      };
    }),
  };
}
export function chainDetailFixture(id: string): HomeChainDetail {
  const index = Number(id.split('-').pop()) || 0;
  const done = [1, 4, 2][index % 3];
  const review = [1, 2, 0][index % 3];
  const progress = [2, 0, 1][index % 3];
  return {
    chain_id: id,
    members: [{ role: 'coordinator', display_name: ['spec-coordinator', 'coordinator', 'soloist'][index % 3], bridge_id: 'mock-bridge-1' }],
    tasks: Array.from({ length: index % 3 === 2 ? 5 : 6 }, (_, task) => ({ state: task < done ? 'done' : task < done + review ? 'in_review' : task < done + review + progress ? 'in_progress' : 'ready' })),
  };
}

export const loadMockFleet: WidgetLoader<FleetBridge[]> = async () => fleetFromWire(fleetFixture());

export type RecallFixtureState = 'live' | 'opted-out' | 'empty' | 'waiting';
/**
 * Wire-shaped /me/widgets/recall fixture: 7 days of half-hour windows for an opted-in bridge
 * (the latency rows repeat daily, so the last 48 windows are the 24-hour sparkline).
 * `now` pins the latest window so "Updated ..." is stable in screenshots.
 */
export function recallFixture(state: RecallFixtureState = 'live', now = Date.UTC(2026, 11, 6, 9, 12)): RecallWire {
  const windowMs = 30 * 60 * 1000;
  const lastStart = now - now % windowMs - windowMs;
  const bridges = [
    { bridge_id: 'mock-bridge-0', enabled: state !== 'opted-out' },
    { bridge_id: 'mock-bridge-1', enabled: false },
  ];
  const WINDOWS = 7 * 48;
  const rows = (w: number): RecallRowWire[] => {
    const i = w % 48;
    const quiet = i === 20 || i === 21; // overnight: no queries, so the line breaks
    const recall = quiet ? 0 : 6 + (i * 7) % 11;
    const search = quiet ? 0 : 2 + (i * 3) % 4;
    const slow = i % 9 === 0 ? 1 : 0;
    const histogram = (count: number): number[] => count ? [0, 1, count - 3 - slow, 2, slow, 0, 0, 0] : [];
    const out: RecallRowWire[] = [];
    if (recall) out.push({ metric: 'recall.latency_ms', count: recall, sum: recall * 14, min: 3, max: slow ? 88 : 42, buckets: histogram(recall) });
    if (search) out.push({ metric: 'recall.search_latency_ms', count: search, sum: search * 9, min: 2, max: 30, buckets: [0, 1, search - 1, 0, 0, 0, 0, 0] });
    if (recall + search) out.push({ metric: 'recall.query_count', count: recall + search, sum: recall + search, min: 1, max: 1 });
    if (recall) out.push({ metric: 'recall.semantic_count', count: Math.round((recall + search) * 0.58), sum: Math.round((recall + search) * 0.58), min: 1, max: 1 });
    if (i % 4 === 0) out.push({ metric: 'recall.hint_fired_count', count: 3, sum: 3, min: 1, max: 1 });
    if (i % 8 === 0) out.push({ metric: 'recall.hint_cited_count', count: 1, sum: 1, min: 1, max: 1 });
    const counter = (metric: string, count: number) => { if (count) out.push({ metric, count, sum: count, min: 1, max: 1 }); };
    counter('recall.hint_duplicate_count', i % 6 === 0 ? 1 : 0);
    counter('recall.hint_none_count', i % 3 === 0 ? 2 : 0);
    // Found but not sent: rare, so most days show one or two reasons.
    counter('recall.hint_unsent_fenced_count', i % 24 === 7 ? 1 : 0);
    counter('recall.hint_unsent_late_count', i % 16 === 3 ? 1 : 0);
    counter('recall.hint_unsent_failed_count', w % 97 === 41 ? 1 : 0);
    // Tasks ramp up across the week so the bars differ by day.
    counter('recall.task_attached_count', i % 5 === 0 ? 1 + Math.floor(w / 96) : 0);
    counter('recall.task_empty_count', i % 7 === 0 ? 1 : 0);
    counter('recall.task_unavailable_count', w % 97 === 0 ? 1 : 0);
    out.push({ metric: 'recall.index_docs', count: 40, sum: 40 * (1812 + i), min: 1812 + i, max: 1812 + i });
    out.push({ metric: 'recall.index_vectors', count: 40, sum: 40 * (1640 + i), min: 1640 + i, max: 1640 + i });
    out.push({ metric: 'recall.worker_rss_bytes', count: 40, sum: 40 * 431_000_000, min: 431_000_000, max: 431_000_000 });
    out.push({ metric: 'recall.worker_state', count: 40, sum: 80, min: 2, max: 2 });
    return out;
  };
  return {
    window_ms: windowMs,
    grafana_dashboard_url: 'https://grafana.example.net/d/heimdall-recall',
    bridges: state === 'empty' ? [] : bridges.map(({ bridge_id, enabled }) => ({
      bridge_id, telemetry_enabled: enabled,
      windows: !enabled || state === 'waiting' ? [] : Array.from({ length: WINDOWS }, (_, w) => rows(w).map((row) => ({ window_start_ms: lastStart - (WINDOWS - 1 - w) * windowMs, row }))).flat(),
    })),
  };
}

export type TokenUsageFixtureState = 'live' | 'opted-out' | 'quiet' | 'empty';
/**
 * /me/widgets/token-usage: mock-bridge-0 runs Claude and Codex (one Codex window unpriced),
 * mock-bridge-1 runs Claude, mock-bridge-2 has telemetry off. Windows hold only non-zero usage rows.
 */
export function tokenUsageFixture(state: TokenUsageFixtureState = 'live', now = Date.UTC(2026, 11, 6, 9, 12)): TokenUsageWire {
  const windowMs = 30 * 60 * 1000;
  const lastStart = now - now % windowMs - windowMs;
  const row = (metric: string, provider: string, sum: number, count = 1): TokenUsageRowWire => ({ metric, provider, sum, count });
  const usage = (provider: string, scale: number, unpriced = 0): TokenUsageRowWire[] => [
    row('usage.input_tokens', provider, 1_000 * scale),
    row('usage.cache_read_tokens', provider, 20_000 * scale),
    row('usage.cache_write_tokens', provider, 2_000 * scale),
    row('usage.output_tokens', provider, 500 * scale),
    row('usage.reasoning_tokens', provider, 100 * scale),
    row('usage.cost_usd_micros', provider, 25_000 * scale),
    ...(unpriced ? [row('usage.unpriced_count', provider, unpriced, unpriced)] : []),
  ];
  const live = state === 'live';
  return {
    window_ms: windowMs,
    bridges: state === 'empty' ? [] : [
      { bridge_id: 'mock-bridge-0', telemetry_enabled: state !== 'opted-out', windows: !live ? [] : [
        { window_start_ms: lastStart - 6 * windowMs, rows: [...usage('claude', 2), ...usage('codex', 1)] },
        { window_start_ms: lastStart - 2 * windowMs, rows: usage('codex', 1, 2) },
        { window_start_ms: lastStart, rows: usage('claude', 1) },
      ] },
      { bridge_id: 'mock-bridge-1', telemetry_enabled: state !== 'opted-out', windows: !live ? [] : [
        { window_start_ms: lastStart - windowMs, rows: usage('claude', 3) },
      ] },
      { bridge_id: 'mock-bridge-2', telemetry_enabled: false, windows: [] },
    ],
  };
}
