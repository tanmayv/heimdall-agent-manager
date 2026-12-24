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
