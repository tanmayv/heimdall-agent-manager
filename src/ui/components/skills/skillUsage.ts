/**
 * Pure usage shaping for the Skills section (docs/plans/skills-catalog-and-usage.md
 * §5.3, §6.2, §6.3, §6.6; ticket T9): ranges, daily series, sparkline points, the
 * per-provider and per-agent tables, list-card usage lines and per-bridge delivery
 * flags. Kept free of React so `tests/ui_skills_usage_test.ts` covers it.
 *
 * Quality labels come from the API's `quality` rows (REQ-SKILL-7). This module only
 * turns the API's enum into words; it never decides which provider is tracked how.
 */
import type {
  SkillBridgeDelivery,
  SkillDeliveryReason,
  SkillInstall,
  SkillUsageEventView,
  SkillUsageQuality,
  SkillUsageQualityRow,
  SkillUsageReport,
  SkillUsageRow,
  SkillUsageSignal,
} from '../../api/skillCatalog';
import { isRuntimeTransport, runtimeTransportOr, runtimeTransportTraits } from '../../api/runtimeTransport';

/* ------------------------------------------------------------------ *
 * Ranges and the daily series
 * ------------------------------------------------------------------ */

export const USAGE_RANGES = [7, 30, 90] as const;
export type UsageRangeDays = (typeof USAGE_RANGES)[number];

export function isUsageRange(value: unknown): value is UsageRangeDays {
  return (USAGE_RANGES as readonly number[]).includes(Number(value));
}

const DAY_MS = 24 * 60 * 60 * 1000;

export function utcDay(ms: number): string {
  return new Date(ms).toISOString().slice(0, 10);
}

/** The last `days` UTC days ending today, oldest first, with the from/to bounds. */
export function usageRange(days: number, now = Date.now()): { from: string; to: string; days: string[] } {
  const count = Math.max(1, Math.floor(days));
  const list: string[] = [];
  for (let i = count - 1; i >= 0; i -= 1) list.push(utcDay(now - i * DAY_MS));
  return { from: list[0], to: list[list.length - 1], days: list };
}

export interface UsageDay {
  day: string;
  loads: number;
}

/** One entry per day of the range (zero-filled) from `group_by=day` rows. */
export function dailyUsageSeries(rows: readonly SkillUsageRow[], days: readonly string[]): UsageDay[] {
  const byDay = new Map<string, number>();
  for (const row of rows) byDay.set(row.key.slice(0, 10), (byDay.get(row.key.slice(0, 10)) || 0) + row.loads);
  return days.map((day) => ({ day, loads: byDay.get(day) || 0 }));
}

export function totalLoads(rows: readonly { loads: number }[]): number {
  return rows.reduce((sum, row) => sum + (Number(row.loads) || 0), 0);
}

/** Bar geometry for the daily chart: one bar per day, tallest = full height. */
export function usageBars(series: readonly UsageDay[], width: number, height: number, gap: number) {
  const top = Math.max(0, ...series.map((entry) => entry.loads));
  const bar = series.length ? (width - gap * (series.length - 1)) / series.length : 0;
  return series.map((entry, i) => {
    const h = top > 0 ? (height * entry.loads) / top : 0;
    return { ...entry, x: i * (bar + gap), y: height - h, width: Math.max(bar, 0), height: h };
  });
}

/** `points` for an SVG polyline over `values`, oldest left; flat at the bottom when all zero. */
export function sparklinePoints(values: readonly number[], width: number, height: number, pad = 1): string {
  if (values.length === 0) return '';
  const top = Math.max(0, ...values);
  const span = values.length > 1 ? (width - 2 * pad) / (values.length - 1) : 0;
  return values
    .map((value, i) => {
      const x = values.length > 1 ? pad + i * span : width / 2;
      const y = top > 0 ? height - pad - ((height - 2 * pad) * value) / top : height - pad;
      return `${round(x)},${round(y)}`;
    })
    .join(' ');
}

function round(value: number): number {
  return Math.round(value * 100) / 100;
}

export function usageDayLabel(day: string): string {
  const ms = Date.parse(`${day}T00:00:00Z`);
  if (!Number.isFinite(ms)) return day;
  return new Date(ms).toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short', timeZone: 'UTC' });
}

export function loadsPhrase(loads: number): string {
  return `${loads.toLocaleString('en-GB')} ${loads === 1 ? 'load' : 'loads'}`;
}

/* ------------------------------------------------------------------ *
 * Quality labels (read from the API)
 * ------------------------------------------------------------------ */

export const QUALITY_LABEL: Record<SkillUsageQuality, string> = {
  exact: 'Exact',
  best_effort: 'Best-effort',
  not_tracked: 'Not tracked',
};

export const QUALITY_TONE: Record<SkillUsageQuality, 'success' | 'info' | 'neutral'> = {
  exact: 'success',
  best_effort: 'info',
  not_tracked: 'neutral',
};

/** Decided on transport traits, never on names (G9): the structured runtime keeps its label. */
export function transportLabel(transport: string): string {
  if (transport && !isRuntimeTransport(transport)) return transport;
  const traits = runtimeTransportTraits(runtimeTransportOr(transport));
  return traits.structuredChat ? traits.label : 'terminal';
}

export interface ProviderQuality {
  /** '' when the API sent no row for the provider. */
  quality: SkillUsageQuality | '';
  /** The words shown in the table, e.g. "Exact" or "Exact (terminal), Best-effort (ACP)". */
  label: string;
}

/**
 * The quality of one provider as the API reports it. When transports differ the
 * label names each one; a provider the API did not list reads "Unknown".
 */
export function providerQuality(provider: string, quality: readonly SkillUsageQualityRow[]): ProviderQuality {
  const rows = quality.filter((row) => row.provider === provider);
  if (rows.length === 0) return { quality: '', label: 'Unknown' };
  const distinct = Array.from(new Set(rows.map((row) => row.quality)));
  if (distinct.length === 1) return { quality: distinct[0], label: QUALITY_LABEL[distinct[0]] };
  // Mixed: lead with the best quality the provider reaches.
  const best = (['exact', 'best_effort', 'not_tracked'] as const).find((q) => distinct.includes(q)) || distinct[0];
  return {
    quality: best,
    label: rows.map((row) => `${QUALITY_LABEL[row.quality]} (${transportLabel(row.transport)})`).join(', '),
  };
}

export interface ProviderUsageRow {
  provider: string;
  loads: number;
  quality: SkillUsageQuality | '';
  qualityLabel: string;
}

/** Rows of a `group_by=provider` report with the API's quality for each, most loads first. */
export function providerUsageRows(report: SkillUsageReport | undefined): ProviderUsageRow[] {
  if (!report) return [];
  return report.rows
    .filter((row) => row.key)
    .map((row) => {
      const q = providerQuality(row.key, report.quality);
      return { provider: row.key, loads: row.loads, quality: q.quality, qualityLabel: q.label };
    })
    .sort((a, b) => b.loads - a.loads || a.provider.localeCompare(b.provider));
}

/** Providers the API reports as not tracked on every transport it lists, sorted. */
export function notTrackedProviders(quality: readonly SkillUsageQualityRow[]): string[] {
  const providers = Array.from(new Set(quality.map((row) => row.provider))).filter(Boolean);
  return providers
    .filter((provider) => quality.filter((row) => row.provider === provider).every((row) => row.quality === 'not_tracked'))
    .sort();
}

/* ------------------------------------------------------------------ *
 * Agents, events and list lines
 * ------------------------------------------------------------------ */

export interface AgentUsageRow {
  agentId: string;
  name: string;
  loads: number;
}

/** Rows of a `group_by=agent` report named through `nameOf`, most loads first. */
export function agentUsageRows(report: SkillUsageReport | undefined, nameOf: (agentId: string) => string): AgentUsageRow[] {
  if (!report) return [];
  return report.rows
    .map((row) => ({ agentId: row.key, name: row.key ? nameOf(row.key) || row.key : 'Unknown agent', loads: row.loads }))
    .sort((a, b) => b.loads - a.loads || a.name.localeCompare(b.name));
}

export const SIGNAL_LABEL: Record<SkillUsageSignal, string> = {
  skill_tool: 'Skill tool',
  file_read: 'Read SKILL.md',
  command_read: 'Shell read',
  self_report: 'Self-report',
};

export function signalLabel(signal: string): string {
  return SIGNAL_LABEL[signal as SkillUsageSignal] || signal;
}

/** Events in display order (newest first), whatever order they arrived in. */
export function sortUsageEvents(events: readonly SkillUsageEventView[]): SkillUsageEventView[] {
  return [...events].sort((a, b) => b.seq - a.seq);
}

/** The usage line on a list card, from `loads_30d` and `last_used_at`. */
export function skillUsageLine(loads30d: number, lastUsedAt: string, now = Date.now()): string {
  if (!loads30d) return lastUsedAt ? `Not used in 30 days · last used ${relativeDay(lastUsedAt, now)}` : 'Not used in 30 days';
  const times = loads30d === 1 ? 'once' : `${loads30d.toLocaleString('en-GB')} times`;
  return lastUsedAt ? `Used ${times} in 30 days · last used ${relativeDay(lastUsedAt, now)}` : `Used ${times} in 30 days`;
}

export function relativeDay(value: string, now = Date.now()): string {
  const ms = Date.parse(value);
  if (!Number.isFinite(ms)) return value;
  const days = Math.floor((utcMidnight(now) - utcMidnight(ms)) / DAY_MS);
  if (days <= 0) return 'today';
  if (days === 1) return 'yesterday';
  if (days < 30) return `${days} days ago`;
  return new Date(ms).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC' });
}

function utcMidnight(ms: number): number {
  return Date.parse(`${utcDay(ms)}T00:00:00Z`);
}

/** Slugs a `group_by=skill` report shows loads for (the provider filter's match set). */
export function slugsWithLoads(report: SkillUsageReport | undefined): Set<string> {
  return new Set((report?.rows || []).filter((row) => row.loads > 0 && row.key).map((row) => row.key));
}

/** Provider filter choices: providers with loads plus every provider the API lists. */
export function usageProviderOptions(report: SkillUsageReport | undefined): string[] {
  if (!report) return [];
  const names = new Set<string>();
  for (const row of report.rows) if (row.key) names.add(row.key);
  for (const row of report.quality) if (row.provider) names.add(row.provider);
  return Array.from(names).sort();
}

/* ------------------------------------------------------------------ *
 * Per-bridge delivery flags (§4.3)
 * ------------------------------------------------------------------ */

export const DELIVERY_REASON_WORDS: Record<Exclude<SkillDeliveryReason, ''>, string> = {
  vault_locked: 'vault locked',
  not_sealed: 'not sealed',
  invalid: 'invalid',
  limit: 'over the limit',
};

export type DeliveryFlag = 'needs_update' | 'not_delivered' | 'delivered' | 'waiting';

export interface DeliveryView {
  bridgeId: string;
  name: string;
  flag: DeliveryFlag;
  /** The sentence shown for the bridge. */
  text: string;
}

/**
 * One line per bridge. "Not delivered" needs a report newer than the newest change
 * to the skill's installs (§4.3) and a skipped row; older skips may already be fixed
 * and read as "waiting for the next report" instead.
 */
export function deliveryViews(deliveries: readonly SkillBridgeDelivery[], installs: readonly SkillInstall[]): DeliveryView[] {
  const changedAt = installs.reduce((latest, install) => (install.updated_at > latest ? install.updated_at : latest), '');
  return deliveries.map((d) => {
    const name = d.bridge_label || d.bridge_id;
    if (d.needs_update) {
      return { bridgeId: d.bridge_id, name, flag: 'needs_update' as const, text: `Bridge needs an update to receive added skills.` };
    }
    if (d.skipped > 0) {
      const fresh = !changedAt || d.last_reported_at > changedAt;
      const why = d.reason ? DELIVERY_REASON_WORDS[d.reason as Exclude<SkillDeliveryReason, ''>] || d.reason : 'skipped';
      if (fresh) {
        const held = d.delivered > 0 ? ` Delivered to ${d.delivered} other ${d.delivered === 1 ? 'agent' : 'agents'}.` : '';
        return { bridgeId: d.bridge_id, name, flag: 'not_delivered' as const, text: `Not delivered: ${why}.${held}` };
      }
      return { bridgeId: d.bridge_id, name, flag: 'waiting' as const, text: `Skipped earlier (${why}); waiting for the next report.` };
    }
    const revision = d.revision > 0 ? `, revision ${d.revision}` : '';
    return {
      bridgeId: d.bridge_id,
      name,
      flag: 'delivered' as const,
      text: `Delivered to ${d.delivered} ${d.delivered === 1 ? 'agent' : 'agents'}${revision}.`,
    };
  });
}
