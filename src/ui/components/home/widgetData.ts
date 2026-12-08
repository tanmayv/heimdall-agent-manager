import type { ChainListItem } from '../../api/endpoints/tasks';

export type WidgetResource<T> =
  | { status: 'loading' }
  | { status: 'error'; message: string }
  | { status: 'ready'; data: T };
export type WidgetLoader<T> = (signal: AbortSignal) => Promise<T>;
export type ActivityMetric = 'tasks_completed' | 'active_chains' | 'agent_instances' | 'bridges_connected';
export const ACTIVITY_METRICS: { id: ActivityMetric; label: string; unit: string }[] = [
  { id: 'tasks_completed', label: 'Tasks completed', unit: 'tasks completed' },
  { id: 'active_chains', label: 'Active chains', unit: 'active chains' },
  { id: 'agent_instances', label: 'Agent instances', unit: 'agent instances' },
  { id: 'bridges_connected', label: 'Connected bridges', unit: 'connected bridges' },
];
export interface ActivityDay { date: string; value: number; future?: boolean }
export interface ActivityData {
  metric: ActivityMetric;
  kind: 'counter' | 'gauge';
  days: ActivityDay[];
  levels: number[];
  summary: { total?: number; average?: number; best: ActivityDay; activeDays: number; streakDays: number };
}

export function localDate(date: Date): string {
  return `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;
}
export function dateFromKey(key: string): Date { return new Date(`${key}T12:00:00`); }
/** Values are supplied by the loader; the view never recomputes level edges. */
export function activityLevel(value: number, levels: number[]): number {
  if (value <= 0) return 0;
  let level = 1;
  for (let i = 1; i < Math.min(4, levels.length); i++) if (value > levels[i]) level = i + 1;
  return level;
}

export function summarizeActivity(days: ActivityDay[], kind: ActivityData['kind']): ActivityData['summary'] {
  const elapsed = days.filter((day) => !day.future);
  const total = elapsed.reduce((sum, day) => sum + day.value, 0);
  const best = elapsed.reduce((a, b) => b.value > a.value ? b : a, elapsed[0] || { date: '', value: 0 });
  let streakDays = 0;
  for (let i = elapsed.length - 1; i >= 0 && elapsed[i].value > 0; i--) streakDays++;
  return {
    ...(kind === 'counter' ? { total } : { average: elapsed.length ? total / elapsed.length : 0 }),
    best, activeDays: elapsed.filter((day) => day.value > 0).length, streakDays,
  };
}

export interface UptimeDay { date: string; state: 'up' | 'partial' | 'down' | 'none'; downSeconds: number }
export interface UptimeBridge {
  id: string; label: string; online: boolean; uptimePercent: number; connectedFor: string; incidents: number; days: UptimeDay[];
}
export interface UptimeData { connected: number; total: number; uptimePercent: number; bridges: UptimeBridge[] }
export interface FleetOverride { id: string; agent: string; provider: string; provider_profile?: string; model: string }
export interface FleetBridge { id: string; label: string; os: string; agents: number; online: boolean; provider: string; provider_profile?: string; model: string; overrides: FleetOverride[]; availableAgents?: { agent_id: string; name: string }[]; catalog?: import('../tasks/fleetSelection').FleetProviderCapability[] }
export function activeWidgetChains(chains: ChainListItem[]): ChainListItem[] {
  return chains.filter((chain) => chain.status.toLowerCase() === 'active')
    .sort((a, b) => (Date.parse(b.updatedAt) || 0) - (Date.parse(a.updatedAt) || 0) || a.chainId.localeCompare(b.chainId));
}
export function chainWidgetPage(chains: ChainListItem[], page: number) {
  const index = Math.max(0, Math.min(Math.trunc(page) || 0, Math.max(0, Math.ceil(chains.length / 3) - 1)));
  return { index, rows: chains.slice(index * 3, index * 3 + 3), start: chains.length ? index * 3 + 1 : 0, end: Math.min(index * 3 + 3, chains.length) };
}
export interface ChainProgress { total: number; done: number; review: number; progress: number }
export function chainProgress(tasks: { state?: string; status?: string }[]): ChainProgress {
  const count = (state: string) => tasks.filter((task) => (task.state || task.status) === state).length;
  return { total: tasks.length, done: count('done'), review: count('in_review'), progress: count('in_progress') };
}

export interface ActivityWire {
  metric: ActivityMetric; kind: 'counter' | 'gauge'; tz: string; from: string; to: string; tracking_since: string;
  days: { date: string; value: number }[]; levels: number[];
  summary: { total?: number; avg?: number; best: ActivityDay; active_days: number; streak_days: number };
}
export interface UptimeWire {
  tz: string; window_days: number;
  fleet: { connected: number; total: number; uptime_pct: number };
  bridges: { bridge_id: string; label: string; status: string; connected_since: string; uptime_pct: number; incidents: number; days: { date: string; down_s: number; state: UptimeDay['state'] }[] }[];
}
export interface FleetWire {
  providers?: import('../tasks/fleetSelection').FleetProviderCapability[];
  bridges: { bridge_id: string; label: string; machine_os: string; status: string; agent_count: number }[];
  defaults: Record<string, { bridge_id: string; provider: string; model: string; updated_at: string }>;
  overrides: Record<string, { bridge_id: string; agent_id: string; provider: string; model: string; updated_at: string }[]>;
  agents: { bridge_id: string; agents: { agent_id: string; name: string }[] }[];
}
export interface HomeChainRow { chain_id: string; title: string; status: string; project_name: string; updated_at: string; user_validation_count?: number }
export interface HomeChainPage { chains: HomeChainRow[]; total: number; next_cursor: string }
export interface HomeChainDetail { chain_id: string; members: { role: string; display_name: string; bridge_id: string; bridge_label?: string }[]; tasks: { state: string }[] }

export function activityFromWire(data: ActivityWire): ActivityData {
  const end = dateFromKey(data.to); end.setDate(end.getDate() + 6 - end.getDay());
  const values = new Map(data.days.map((day) => [day.date, day.value]));
  const days = Array.from({ length: 371 }, (_, index) => {
    const date = new Date(end); date.setDate(date.getDate() - 370 + index);
    const key = localDate(date);
    return { date: key, value: values.get(key) || 0, future: key > data.to };
  });
  return { metric: data.metric, kind: data.kind, days, levels: data.levels, summary: { total: data.summary.total, average: data.summary.avg, best: data.summary.best, activeDays: data.summary.active_days, streakDays: data.summary.streak_days } };
}
/** The last `count` day keys ending today, in the wire's day zone (the Hub reports UTC days). */
function wireDayKeys(count: number, today: Date, tz: string): string[] {
  return Array.from({ length: count }, (_, index) => {
    if (tz === 'UTC') return new Date(today.getTime() - (count - 1 - index) * 86400000).toISOString().slice(0, 10);
    const date = new Date(today); date.setDate(date.getDate() - count + 1 + index);
    return localDate(date);
  });
}
export function uptimeFromWire(data: UptimeWire, today = new Date()): UptimeData {
  return {
    connected: data.fleet.connected, total: data.fleet.total, uptimePercent: data.fleet.uptime_pct,
    bridges: data.bridges.map((bridge) => {
      const since = Date.parse(bridge.connected_since);
      const hours = Number.isFinite(since) ? Math.max(0, Math.floor((today.getTime() - since) / 3600000)) : null;
      const days = new Map(bridge.days.map((day) => [day.date, day]));
      return {
        id: bridge.bridge_id, label: bridge.label, online: bridge.status === 'online', uptimePercent: bridge.uptime_pct, incidents: bridge.incidents,
        connectedFor: hours === null ? '' : `${Math.floor(hours / 24)}d ${hours % 24}h`,
        // A day the Hub did not observe is unknown, never shown as uptime.
        days: wireDayKeys(data.window_days, today, data.tz).map((key) => {
          const day = days.get(key);
          return { date: key, state: day?.state || 'none', downSeconds: day?.down_s || 0 };
        }),
      };
    }),
  };
}
export function fleetFromWire(data: FleetWire): FleetBridge[] {
  return data.bridges.map((bridge) => ({
    id: bridge.bridge_id, label: bridge.label, os: bridge.machine_os, online: bridge.status === 'online', agents: bridge.agent_count,
    provider: data.defaults[bridge.bridge_id].provider, model: data.defaults[bridge.bridge_id].model,
    catalog: data.providers,
    availableAgents: data.agents.find((entry) => entry.bridge_id === bridge.bridge_id)?.agents || [],
    overrides: (data.overrides[bridge.bridge_id] || []).map((item) => ({
      id: item.agent_id, agent: data.agents.find((entry) => entry.bridge_id === bridge.bridge_id)?.agents.find((agent) => agent.agent_id === item.agent_id)?.name || 'Agent',
      provider: item.provider, model: item.model,
    })),
  }));
}

/* Recall health (opt-in bridge telemetry, 30-minute windows; docs/bridge-telemetry.md). */
export interface RecallRowWire { metric: string; provider?: string; count: number; sum: number; min: number; max: number; buckets?: number[] }
export interface RecallWire {
  window_ms: number;
  grafana_dashboard_url: string;
  bridges: { bridge_id: string; telemetry_enabled: boolean; windows: { window_start_ms: number; row: RecallRowWire }[] | null }[];
}
export type RecallStatus = 'ready' | 'warming' | 'unavailable' | 'off';
export interface RecallPoint { start: number; p50: number | null; p95: number | null; queries: number }
export interface RecallWindowStats {
  status: RecallStatus | null;
  queries: number; searches: number;
  p50: number | null; p95: number | null;
  hintsFired: number; hintsCited: number;
  docs: number | null; vectors: number | null; workerBytes: number | null;
}
/** Outcome counts for one UTC day (sum of that day's 30-minute windows). */
export interface RecallDay {
  /** UTC midnight, ms. */
  day: number;
  /**
   * User messages: a new hint, relevant but already shown in that chat, no hint (too short or nothing relevant),
   * or relevant hits found but not sent: fenced (vault locked or index busy), late (answered or too old by then)
   * or failed (the notice was refused or dropped before reaching the agent).
   */
  messages: { fresh: number; sent: number; none: number; fenced: number; late: number; failed: number };
  /** Task leases: prior work attached, nothing relevant, or not loaded (timeout, busy, warming up). */
  tasks: { attached: number; empty: number; unavailable: number };
}
export const RECALL_DAYS = 7;
const DAY_MS = 24 * 60 * 60 * 1000;
export interface RecallBridge {
  id: string; label: string; enabled: boolean;
  /** End of the latest window (ms), or null before the first window lands. */
  updatedAt: number | null;
  latest: RecallWindowStats | null;
  /** Last 24 hours before the latest window's end, oldest first; one point per received window. */
  series: RecallPoint[];
  /** RECALL_DAYS UTC days ending with the latest window's day, oldest first; days without windows are zero. */
  days: RecallDay[];
}
export interface RecallData { windowMs: number; grafanaUrl: string; bridges: RecallBridge[] }

/** Inclusive upper bounds (ms); bucket 7 is overflow. Mirrors RECALL_TELEMETRY_LATENCY_BOUNDS_MS. */
export const RECALL_LATENCY_BOUNDS_MS = [1, 5, 20, 50, 100, 250, 1000];
/**
 * Mirrors contracts.telemetry_histogram_quantile (src/contracts/bridge_telemetry.odin), so
 * the widget and the Grafana "Heimdall / Recall" dashboard show the same p50/p95.
 */
export function recallQuantile(row: Pick<RecallRowWire, 'count' | 'min' | 'max' | 'buckets'>, q: number): number | null {
  const buckets = row.buckets || [];
  if (row.count < 1 || buckets.length !== RECALL_LATENCY_BOUNDS_MS.length + 1 || q < 0 || q > 1) return null;
  const rank = q * row.count;
  let cumulative = 0;
  for (let i = 0; i < buckets.length; i++) {
    const count = buckets[i];
    if (count === 0) continue;
    if (cumulative + count >= rank || i === buckets.length - 1) {
      const lower = i > 0 ? RECALL_LATENCY_BOUNDS_MS[i - 1] : 0;
      const upper = i < RECALL_LATENCY_BOUNDS_MS.length ? RECALL_LATENCY_BOUNDS_MS[i] : Math.max(row.max, lower);
      const value = lower + (upper - lower) * Math.max(rank - cumulative, 0) / count;
      return Math.min(Math.max(value, row.min), row.max);
    }
    cumulative += count;
  }
  return null;
}
/** Same rule as the dashboard's Status panel: never an average of worker states. */
export function recallStatus(row: Pick<RecallRowWire, 'min' | 'max'> | undefined): RecallStatus | null {
  if (!row) return null;
  if (row.max === 3) return 'unavailable';
  if (row.min === 2) return 'ready';
  return row.max >= 1 ? 'warming' : 'off';
}
function recallWindowStats(rows: Map<string, RecallRowWire>): RecallWindowStats {
  const recall = rows.get('recall.latency_ms');
  const search = rows.get('recall.search_latency_ms');
  const queries = recall?.count || 0;
  const searches = search?.count || 0;
  const mean = (metric: string) => { const row = rows.get(metric); return row ? Math.round(row.sum / row.count) : null; };
  return {
    status: recallStatus(rows.get('recall.worker_state')),
    queries, searches,
    p50: recall ? recallQuantile(recall, 0.5) : null,
    p95: recall ? recallQuantile(recall, 0.95) : null,
    hintsFired: rows.get('recall.hint_fired_count')?.count || 0,
    hintsCited: rows.get('recall.hint_cited_count')?.count || 0,
    docs: mean('recall.index_docs'), vectors: mean('recall.index_vectors'), workerBytes: mean('recall.worker_rss_bytes'),
  };
}
export function recallFromWire(data: RecallWire, labels: Record<string, string> = {}): RecallData {
  return {
    windowMs: data.window_ms,
    grafanaUrl: data.grafana_dashboard_url || '',
    bridges: data.bridges.map((bridge) => {
      const windows = new Map<number, Map<string, RecallRowWire>>();
      for (const item of bridge.windows || []) {
        const rows = windows.get(item.window_start_ms) || new Map<string, RecallRowWire>();
        // Per-provider rows (instance resources) are not part of the Recall view.
        if (!item.row.provider) rows.set(item.row.metric, item.row);
        windows.set(item.window_start_ms, rows);
      }
      const starts = [...windows.keys()].sort((a, b) => a - b);
      const last = starts[starts.length - 1];
      const count = (rows: Map<string, RecallRowWire>, metric: string) => rows.get(metric)?.count || 0;
      const lastDay = last === undefined ? 0 : last - last % DAY_MS;
      const days: RecallDay[] = last === undefined ? [] : Array.from({ length: RECALL_DAYS }, (_, i) => ({
        day: lastDay - (RECALL_DAYS - 1 - i) * DAY_MS,
        messages: { fresh: 0, sent: 0, none: 0, fenced: 0, late: 0, failed: 0 }, tasks: { attached: 0, empty: 0, unavailable: 0 },
      }));
      for (const start of starts) {
        const day = days[RECALL_DAYS - 1 - (lastDay - (start - start % DAY_MS)) / DAY_MS];
        if (!day) continue;
        const rows = windows.get(start)!;
        day.messages.fresh += count(rows, 'recall.hint_fired_count');
        day.messages.sent += count(rows, 'recall.hint_duplicate_count');
        day.messages.none += count(rows, 'recall.hint_none_count');
        day.messages.fenced += count(rows, 'recall.hint_unsent_fenced_count');
        day.messages.late += count(rows, 'recall.hint_unsent_late_count');
        day.messages.failed += count(rows, 'recall.hint_unsent_failed_count');
        day.tasks.attached += count(rows, 'recall.task_attached_count');
        day.tasks.empty += count(rows, 'recall.task_empty_count');
        day.tasks.unavailable += count(rows, 'recall.task_unavailable_count');
      }
      const recent = last === undefined ? [] : starts.filter((start) => start > last - DAY_MS);
      const series = recent.map((start) => {
        const stats = recallWindowStats(windows.get(start)!);
        return { start, p50: stats.p50, p95: stats.p95, queries: stats.queries };
      });
      return {
        id: bridge.bridge_id, label: labels[bridge.bridge_id] || bridge.bridge_id, enabled: bridge.telemetry_enabled,
        updatedAt: last === undefined ? null : last + data.window_ms,
        latest: last === undefined ? null : recallWindowStats(windows.get(last)!),
        series, days,
      };
    }),
  };
}
