import type { TaskWire } from '../../api/taskWire';
import { taskNeedsYou } from '../tasks/taskActions';
import { normalizeTaskState } from '../tasks/taskV2Types';
import { attemptInfo, countedTotal, progressCounts, ticketAsk, type TicketAsk } from '../tasks/ticketModel';
import { buildMemberCurrentTaskMap, type MemberCurrentTask } from './chainMemberTickets';

/**
 * The chain panel beside the conversation: what needs you, who is working on
 * what, and how far the chain is. Pure helpers so the header badge and the
 * panel read the same numbers.
 */

/** Short label on a needs-you card. */
export const NEEDS_YOU_LABELS: Record<TicketAsk, string> = {
  review: 'Review',
  answer: 'Decision',
  agent_down: 'Agent not running',
  publish: 'Draft',
};

/** The button that resolves the ask (it opens the ticket at the right place). */
export const NEEDS_YOU_ACTIONS: Record<TicketAsk, string> = {
  review: 'Review',
  answer: 'Answer',
  agent_down: 'Open ticket',
  publish: 'Open draft',
};

export interface NeedsYouItem {
  task: TaskWire;
  ask: TicketAsk;
}

const ASK_ORDER: Record<TicketAsk, number> = { review: 0, answer: 1, agent_down: 2, publish: 3 };

function updatedMs(task: TaskWire): number {
  const t = Date.parse(String(task.updated_at || task.created_at || ''));
  return Number.isNaN(t) ? 0 : t;
}

/** Open tickets waiting on you: reviews first, then decisions, newest first within each. */
export function needsYouItems(tasks: readonly TaskWire[]): NeedsYouItem[] {
  const items: NeedsYouItem[] = [];
  for (const task of tasks) {
    const state = normalizeTaskState(task.state);
    if (state === 'done' || state === 'cancelled') continue;
    if (!taskNeedsYou(task)) continue;
    const ask = ticketAsk(task);
    if (ask) items.push({ task, ask });
  }
  return items.sort((a, b) => ASK_ORDER[a.ask] - ASK_ORDER[b.ask] || updatedMs(b.task) - updatedMs(a.task));
}

export interface ChainMemberLike {
  agentInstanceId?: string;
  agent_instance_id?: string;
  displayName?: string;
  display_name?: string;
  runtimeStatus?: string;
  runtime_status?: string;
}

export interface RunningAgent {
  instanceId: string;
  name: string;
  current: MemberCurrentTask;
  attemptLabel: string;
}

export interface ChainAgents {
  running: RunningAgent[];
  idle: { instanceId: string; name: string; status: string }[];
}

function memberId(m: ChainMemberLike): string {
  return String(m.agentInstanceId || m.agent_instance_id || '');
}

/** Members holding a lease (working or reviewing a ticket) and everyone else. */
export function chainAgents(members: readonly ChainMemberLike[], tasks: readonly TaskWire[]): ChainAgents {
  const current = buildMemberCurrentTaskMap(tasks);
  const running: RunningAgent[] = [];
  const idle: ChainAgents['idle'] = [];
  for (const m of members) {
    const id = memberId(m);
    if (!id) continue;
    const name = String(m.displayName || m.display_name || id);
    const cur = current.get(id);
    if (cur) {
      running.push({ instanceId: id, name, current: cur, attemptLabel: cur.kind === 'work' ? attemptInfo(cur.task).label : 'Reviewing' });
    } else {
      idle.push({ instanceId: id, name, status: String(m.runtimeStatus || m.runtime_status || 'stopped').toLowerCase() });
    }
  }
  return { running, idle };
}

export interface ChainPanelProgress {
  done: number;
  /** Tickets that count: cancelled ones are left out. */
  total: number;
  inFlight: number;
}

export function chainPanelProgress(tasks: readonly TaskWire[]): ChainPanelProgress {
  const c = progressCounts(tasks);
  return { done: c.done, total: countedTotal(c), inFlight: c.inProgress + c.inReview };
}

export type OverviewBadge = { count: number; tone: 'attention' | 'running' } | null;

/**
 * The overview button's badge: the needs-you count when anything needs you,
 * else the number of agents working on a ticket (quieter colour), else none.
 */
export function overviewBadge(needsYou: number, running: number): OverviewBadge {
  if (needsYou > 0) return { count: needsYou, tone: 'attention' };
  if (running > 0) return { count: running, tone: 'running' };
  return null;
}

export function overviewButtonLabel(open: boolean, badge: OverviewBadge): string {
  const base = open ? 'Hide chain overview' : 'Show chain overview';
  if (!badge) return base;
  return badge.tone === 'attention'
    ? `${base} (${badge.count} ${badge.count === 1 ? 'needs' : 'need'} you)`
    : `${base} (${badge.count} ${badge.count === 1 ? 'agent' : 'agents'} working)`;
}
