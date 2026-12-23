/**
 * Ticket token-usage refresh pacing (REQ-TTU-5), keyed by task_id.
 *
 * GET /tasks/{id}/token-usage is a hub aggregate like the chain card, so it
 * reuses the chain pacer (chainTokenUsageRefresh.ts): a refresh only for a
 * ticket whose usage card is mounted, at most one per window (leading + one
 * trailing), and a ticket whose events were dropped while hidden refreshes
 * once when shown again.
 *
 * Which ticket a token event is for:
 *   - summary.task_id when the hub sends it (plan v4 section 6: the bucket the
 *     delta went to);
 *   - otherwise every viewed ticket of the event's chain_id. current_task_id is
 *     not used: it is a UI pointer that is cleared while a claim survives and
 *     misses tail usage after a claim-ending verb (plan 3.3, 4.1.3).
 * A chain-wide event also bumps the chain's generation, so a ticket of that
 * chain that was hidden at the time is stale when it is shown again.
 */
import { CHAIN_TOKEN_USAGE_REFRESH_MS, createTokenUsageRefreshPacer } from './chainTokenUsageRefresh';

export const TASK_TOKEN_USAGE_REFRESH_MS = CHAIN_TOKEN_USAGE_REFRESH_MS;

type Invalidate = (taskId: string) => void;

const pacer = createTokenUsageRefreshPacer(TASK_TOKEN_USAGE_REFRESH_MS);
/** chain id -> viewed task id -> view count. */
const viewedByChain = new Map<string, Map<string, number>>();
/** chain id -> count of chain-wide (no task_id) token events. */
const chainGeneration = new Map<string, number>();
/** task id -> the chain generation its last view saw. Bounded by tickets viewed. */
const seenGeneration = new Map<string, number>();
const SEEN_GENERATION_MAX = 2000;

export function isTaskTokenUsageViewed(taskId: string): boolean {
  return pacer.isViewed(taskId);
}

/**
 * Registers a mounted ticket usage card. chainId is the ticket's chain (the
 * chain whose token events can carry its usage). Returns whether changes were
 * missed while it was hidden (the caller refetches once) and the release
 * callback for unmount.
 */
export function retainTaskTokenUsageView(taskId: string, chainId: string = ''): { stale: boolean; release: () => void } {
  if (!taskId) return { stale: false, release: () => {} };
  const view = pacer.retain(taskId);
  const seen = seenGeneration.get(taskId);
  const gen = chainId ? chainGeneration.get(chainId) || 0 : 0;
  const stale = view.stale || (seen !== undefined && gen > seen);
  if (chainId) {
    const tasks = viewedByChain.get(chainId) || new Map<string, number>();
    tasks.set(taskId, (tasks.get(taskId) || 0) + 1);
    viewedByChain.set(chainId, tasks);
  }
  let released = false;
  return {
    stale,
    release: () => {
      if (released) return;
      released = true;
      view.release();
      if (!chainId) return;
      const tasks = viewedByChain.get(chainId);
      const left = (tasks?.get(taskId) || 0) - 1;
      if (tasks && left > 0) { tasks.set(taskId, left); return; }
      tasks?.delete(taskId);
      if (tasks && tasks.size === 0) viewedByChain.delete(chainId);
      seenGeneration.delete(taskId);
      seenGeneration.set(taskId, chainGeneration.get(chainId) || 0);
      if (seenGeneration.size > SEEN_GENERATION_MAX) {
        const oldest = seenGeneration.keys().next().value;
        if (oldest !== undefined) seenGeneration.delete(oldest);
      }
    },
  };
}

/**
 * Paced refresh of the ticket usage a token event changed: the event's task_id,
 * or every viewed ticket of its chain when the hub sent none.
 */
export function requestTaskTokenUsageRefresh(
  { taskId, chainId }: { taskId?: string; chainId?: string },
  invalidate: Invalidate,
  now: number = Date.now(),
): void {
  if (taskId) { pacer.request(taskId, invalidate, now); return; }
  if (!chainId) return;
  chainGeneration.set(chainId, (chainGeneration.get(chainId) || 0) + 1);
  for (const id of viewedByChain.get(chainId)?.keys() || []) pacer.request(id, invalidate, now);
}

/** Test/reset hook: forgets viewers, stale marks, generations and pending timers. */
export function resetTaskTokenUsageRefresh(): void {
  pacer.reset();
  viewedByChain.clear();
  chainGeneration.clear();
  seenGeneration.clear();
}
