/**
 * Pure counting rules behind the global status bar's v1 modules (REQ-BAR-2).
 * Kept free of React and RTK Query so tests can execute them directly.
 */
import type { LiveProject } from '../../../api/endpoints/agentsLive';
import { isLiveRuntimeStatus } from '../../agents/agentModel';

/**
 * Live agent instances across every project. A cross-project chain lists an agent
 * under its own project, so ids are de-duplicated rather than summed per chain.
 */
export function countRunningInstances(projects: readonly LiveProject[] | null | undefined): number {
  const ids = new Set<string>();
  for (const project of projects || []) {
    for (const chain of project.chains || []) {
      for (const agent of chain.liveAgents || []) {
        if (agent.agentInstanceId && isLiveRuntimeStatus(agent.runtimeStatus)) ids.add(agent.agentInstanceId);
      }
    }
  }
  return ids.size;
}

export function formatCount(count: number, capped = false): string {
  return capped ? `${count}+` : String(count);
}
