import type { TaskWire } from '../../api/taskWire';
import type { TaskChainFleet } from '../../api/endpoints/taskChains';
import { getTaskPeople, normalizeTaskState, workLease } from './taskV2Types';

/**
 * External work (docs/plans/external-agents.md 12.7 R1/R2): the task's
 * assignee works in this chain only as an external agent, so Ninjy never
 * launches it; an external session pulls the task over MCP or ham-ctl.
 */
export interface ExternalWorkStatus {
  /** The instance holding the work claim, if any; its session link is fetched from it. */
  holderInstanceId: string;
  /** No session holds the work yet. */
  waiting: boolean;
  /**
   * What the work is doing now:
   * - waiting: no one holds it; an external session can take it.
   * - external: an external session holds it (working, or waiting on rework).
   * - bridge_holder: a Bridge agent still holds it from before the row moved
   *   to external agents. While its claim waits (rework, review) an external
   *   session takes it over with work.start; while it is working (bridgeWorking)
   *   it finishes or is stopped first.
   * - in_review: submitted and in review.
   */
  stage: 'waiting' | 'external' | 'bridge_holder' | 'in_review';
  /** The holder is an external session (its claim has no bridge). */
  externalHolder: boolean;
  /** A Bridge holder's claim is active: it is still working on the task. */
  bridgeWorking: boolean;
}

export function externalWorkStatus(task: TaskWire, fleets: TaskChainFleet[]): ExternalWorkStatus | null {
  const assignee = getTaskPeople(task).assignee;
  if (!assignee) return null;
  const row = fleets.find((f) => f.agent_id === assignee);
  if (row?.runner !== 'external') return null;
  const state = normalizeTaskState(task.state);
  if (state === 'done' || state === 'cancelled') return null;
  const lease: any = workLease(task);
  const holderInstanceId = String(lease?.holder_instance_id || '');
  // An external agent's claim is bridge-less; a Bridge instance's names its bridge.
  const externalHolder = Boolean(holderInstanceId) && !lease?.bridge_id;
  let stage: ExternalWorkStatus['stage'] = 'waiting';
  if (state === 'in_review') stage = 'in_review';
  else if (holderInstanceId) stage = externalHolder ? 'external' : 'bridge_holder';
  const bridgeWorking = stage === 'bridge_holder' && String(lease?.phase || 'active') !== 'waiting';
  return { holderInstanceId, waiting: !holderInstanceId, stage, externalHolder, bridgeWorking };
}

/**
 * The external session that last held the work, from the task's events: the
 * newest work grant without a bridge. While rework or a lifted block waits
 * for a session, the task page names it (work.pending does too).
 */
export function lastExternalSession(events: Array<{ kind?: string; event_id?: number; payload?: any }>): string {
  let best = -1;
  let id = '';
  events.forEach((ev, i) => {
    if (ev?.kind !== 'lease_granted') return;
    const p = ev.payload && typeof ev.payload === 'object' ? ev.payload : {};
    if ((p.kind || 'work') !== 'work' || p.bridge_id || !p.instance_id) return;
    const order = typeof ev.event_id === 'number' ? ev.event_id : i;
    if (order > best) { best = order; id = String(p.instance_id); }
  });
  return id;
}

/**
 * A takeover still waiting for the Bridge holder to confirm it stopped: an
 * ownership stop request with no matching confirmation (same instance, run
 * and command). While its bridge is offline it can wait indefinitely.
 */
export function pendingTakeoverStop(events: Array<{ kind?: string; payload?: any }>): boolean {
  // As the hub folds them (ownership_stop.odin): a confirmation clears its
  // request. Command ids are unique, so the list's order does not matter.
  const requested = new Set<string>();
  const confirmed = new Set<string>();
  for (const ev of events) {
    if (ev?.kind !== 'ownership_stop_requested' && ev?.kind !== 'ownership_stop_confirmed') continue;
    const p = ev.payload && typeof ev.payload === 'object' ? ev.payload : {};
    const key = `${p.instance_id ?? ''}|${p.run_count ?? ''}|${p.command_id ?? ''}`;
    (ev.kind === 'ownership_stop_requested' ? requested : confirmed).add(key);
  }
  for (const key of requested) if (!confirmed.has(key)) return true;
  return false;
}

/**
 * The runtime fields a fleet PUT must repeat so that a capacity or runner
 * change keeps the row's provider, model and profile (the PUT replaces them).
 */
export function staffingRuntime(row: TaskChainFleet): { provider?: string; model?: string; provider_profile?: string } {
  const out: { provider?: string; model?: string; provider_profile?: string } = {};
  if (row.provider) out.provider = row.provider;
  if (row.model) out.model = row.model;
  if (row.provider_profile) out.provider_profile = row.provider_profile;
  return out;
}
