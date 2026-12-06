import type { TaskWire } from '../../api/taskWire';
import { normalizeTaskState } from '../tasks/taskV2Types';

/** The ticket a chain member is on right now, read from the lease it holds. */
export interface MemberCurrentTask {
  task: TaskWire;
  kind: 'work' | 'review';
}

/**
 * holder_instance_id -> the ticket that instance holds a lease on. The hub
 * sends every live lease on the task wire (work and review), so this is what
 * each member is doing; a member with no lease has no ticket. When one
 * instance holds several leases the work lease wins, then the first review.
 */
export function buildMemberCurrentTaskMap(tasks: readonly TaskWire[]): Map<string, MemberCurrentTask> {
  const map = new Map<string, MemberCurrentTask>();
  for (const task of tasks) {
    const state = normalizeTaskState(task.state);
    if (state === 'done' || state === 'cancelled') continue;
    for (const lease of Array.isArray(task.leases) ? task.leases : []) {
      const holder = String(lease?.holder_instance_id || '');
      if (!holder) continue;
      const kind = (lease.kind || 'work') === 'review' ? 'review' : 'work';
      const existing = map.get(holder);
      if (existing && (existing.kind === 'work' || kind === 'review')) continue;
      map.set(holder, { task, kind });
    }
  }
  return map;
}
