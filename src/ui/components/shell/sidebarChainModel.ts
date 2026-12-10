import type { ChainIndicators } from '../../api/endpoints/chainIndicators';
import type { SidebarChainQuery } from '../../api/endpoints/tasks';
import type { SidebarGroupSummary } from '../../api/endpoints/tasks';

/**
 * Compact sidebar chain rows: one glyph says the most urgent state, a small
 * mark says work is waiting to land, and one slot on the right says unread or
 * the time. A field that the current group or filter makes constant is left out.
 */

export type ChainVerdict = 'needs_you' | 'blocked' | 'stalled' | 'running' | 'done' | 'idle';

/** In priority order: the first that holds is the row's glyph. */
export function chainVerdict(ind: ChainIndicators | undefined): ChainVerdict {
  if (!ind) return 'idle';
  const t = ind.tasks;
  if (ind.needsYou > 0) return 'needs_you';
  if (t.blocked > 0) return 'blocked';
  // Work an agent should pick up, and no agent running to do it.
  if (t.ready + t.inProgress > 0 && ind.agentsRunning === 0) return 'stalled';
  if (ind.agentsRunning > 0) return 'running';
  if (t.total > 0 && t.done + t.cancelled === t.total) return 'done';
  return 'idle';
}

// Amber that holds its contrast on light themes too: mixed toward the text colour.
export const WARNING_TONE = 'text-[color-mix(in_oklab,var(--color-warning),var(--color-text-primary)_25%)]';
export const WARNING_FILL = 'bg-[color-mix(in_oklab,var(--color-warning),var(--color-text-primary)_25%)]';

export const VERDICT_META: Record<ChainVerdict, { icon: 'hand' | 'lock' | 'pause' | 'dot' | 'circle-check' | 'moon'; tone: string; label: string }> = {
  needs_you: { icon: 'hand', tone: 'text-danger', label: 'Needs you' },
  blocked: { icon: 'lock', tone: WARNING_TONE, label: 'Blocked' },
  stalled: { icon: 'pause', tone: WARNING_TONE, label: 'Waiting for an agent' },
  running: { icon: 'dot', tone: 'text-accent', label: 'Agents working' },
  done: { icon: 'circle-check', tone: 'text-success', label: 'All done' },
  idle: { icon: 'moon', tone: 'text-muted', label: 'Idle' },
};

export const STALE_MS = 7 * 24 * 60 * 60 * 1000;

export function isStale(lastActivityAt: string, now: number): boolean {
  const at = Date.parse(lastActivityAt);
  return Number.isFinite(at) && now - at > STALE_MS;
}

/** "now", "4m", "2h", "3d", "5w", "1y". */
export function shortAge(at: string, now: number): string {
  const t = Date.parse(at);
  if (!Number.isFinite(t)) return '';
  const s = Math.max(0, Math.floor((now - t) / 1000));
  if (s < 60) return 'now';
  const m = Math.floor(s / 60); if (m < 60) return `${m}m`;
  const h = Math.floor(m / 60); if (h < 24) return `${h}h`;
  const d = Math.floor(h / 24); if (d < 14) return `${d}d`;
  const w = Math.floor(d / 7); if (d < 365) return `${w}w`;
  return `${Math.floor(d / 365)}y`;
}

export type RightSlot =
  | { kind: 'unread'; count: number }
  | { kind: 'unread_inside' }
  | { kind: 'time'; text: string };

/** One slot: the coordinator's unread, else unread elsewhere, else the age. */
export function rightSlot(ind: ChainIndicators | undefined, updatedAt: string, now: number): RightSlot {
  if (ind && ind.unread > 0) return { kind: 'unread', count: ind.unread };
  if (ind && ind.unreadOther > 0) return { kind: 'unread_inside' };
  return { kind: 'time', text: shortAge(ind?.lastActivityAt || updatedAt, now) };
}

/** What the current grouping and filters make redundant on every row. */
export type RowHidden = { landMark: boolean };

export function hiddenForQuery(query: SidebarChainQuery, groupKey: string): RowHidden {
  const pending = query.filters.includes('pending') || (query.mode === 'pending' && groupKey === 'pending');
  return { landMark: pending };
}

/** Group header summary of the loaded rows: "1 needs you · 2 to land", most
 * urgent first, at most two parts, empty when nothing needs a look. */
export function groupSummary(rows: Array<ChainIndicators | undefined>): string {
  const counts: SidebarGroupSummary = { needsYou: 0, blocked: 0, stalled: 0, toLand: 0, partial: false };
  for (const ind of rows) {
    const v = chainVerdict(ind);
    if (v === 'needs_you') counts.needsYou++;
    else if (v === 'blocked') counts.blocked++;
    else if (v === 'stalled') counts.stalled++;
    if (ind && ind.toLand > 0) counts.toLand++;
  }
  return groupSummaryText(counts);
}

/** The header's right side: the two most urgent counts. */
export function groupSummaryText({ needsYou, blocked, stalled, toLand }: SidebarGroupSummary): string {
  const parts: string[] = [];
  if (needsYou) parts.push(`${needsYou} need${needsYou === 1 ? 's' : ''} you`);
  if (blocked) parts.push(`${blocked} blocked`);
  if (stalled) parts.push(`${stalled} stalled`);
  if (toLand) parts.push(`${toLand} to land`);
  return parts.slice(0, 2).join(' · ');
}

/** The chain has someone besides the coordinator worth jumping to. */
export function canExpand(ind: ChainIndicators | undefined): boolean {
  if (!ind) return false;
  return ind.unreadOther > 0 || ind.agentsRunning + ind.agentsStopped > 1;
}

/** Accessible one-line description of a row (title read separately). */
export function rowDescription(ind: ChainIndicators | undefined, verdict: ChainVerdict): string {
  const parts = [VERDICT_META[verdict].label];
  if (!ind) return parts[0];
  const t = ind.tasks;
  if (t.total) parts.push(`${t.done} of ${t.total - t.cancelled} tasks done`);
  if (ind.agentsRunning) parts.push(`${ind.agentsRunning} agent${ind.agentsRunning === 1 ? '' : 's'} running`);
  if (ind.agentsStopped) parts.push(`${ind.agentsStopped} stopped`);
  if (ind.unread) parts.push(`${ind.unread} unread`);
  if (ind.unreadOther) parts.push('unread from other agents');
  if (ind.toLand) parts.push(`${ind.toLand} to land`);
  return parts.join(', ');
}

/** Patch rows with fresher indicators without touching order or paging. */
export function withIndicators<T extends { chainId: string; indicators?: ChainIndicators }>(rows: T[], fresh: Map<string, ChainIndicators>): T[] {
  if (!fresh.size) return rows;
  let changed = false;
  const next = rows.map(row => {
    const ind = fresh.get(row.chainId);
    if (!ind || ind === row.indicators) return row;
    changed = true;
    return { ...row, indicators: ind };
  });
  return changed ? next : rows;
}
