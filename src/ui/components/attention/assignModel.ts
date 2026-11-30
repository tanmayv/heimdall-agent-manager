// Who can take an attention card, and where a new instance of them starts.
import type { AttentionItem } from '../../api/endpoints/attention';
import type { FleetRuntime, FleetSettings } from '../../api/endpoints/bridgeFleet';
import type { BridgeCapability } from '../../api/endpoints/bridgeSupport';
import type { TaskChainFleet } from '../../api/endpoints/taskChains';
import { cardText } from './compactCardModel';

export type AssignCandidate = { agentId: string; name: string };

/**
 * The hub decides; this leaves out whom it would refuse (attention_task_decider_check,
 * reviewers of a fix) and suggests an agent of the chain that can start.
 */
export function assignCandidates({ item, agents, fleets, coordinatorAgentId, assignee, reviewers }: {
  item: AttentionItem;
  agents: readonly any[];
  fleets: readonly TaskChainFleet[];
  coordinatorAgentId: string;
  assignee: string;
  reviewers: readonly string[];
}): { suggested: AssignCandidate | null; inChain: AssignCandidate[]; others: AssignCandidate[] } {
  const task = item.kind === 'task';
  const fix = item.type === 'fix';
  const review = task && item.type === 'approve';
  const refused = new Set<string>([
    ...(task && !fix && coordinatorAgentId ? [coordinatorAgentId] : []),
    ...(review && assignee ? [assignee] : []),
    ...(review || (task && fix) ? reviewers : []),
  ]);
  const candidates = agents
    .filter((agent) => String(agent.agent_id ?? '').startsWith('agt_') && String(agent.state || 'active').toLowerCase() === 'active' && !refused.has(agent.agent_id))
    .map((agent) => ({ agentId: String(agent.agent_id), name: cardText(agent.name || agent.display_name || agent.slug, 40, [agent.agent_id]) || 'Agent' }))
    .sort((a, b) => a.name.localeCompare(b.name));
  const row = (agent: AssignCandidate) => fleets.find((fleet) => fleet.agent_id === agent.agentId);
  const inChain = candidates.filter((agent) => row(agent) && !row(agent)!.paused);
  const others = candidates.filter((agent) => !row(agent));
  // Asking the agent that is waiting, or its coordinator, adds no second opinion.
  const asking = (agent: AssignCandidate) => agent.agentId === coordinatorAgentId || agent.agentId === assignee ||
    agent.name === cardText(item.context.agent_name, 40);
  const suggested = inChain.find((agent) => !asking(agent) && row(agent)!.effective?.bridge_id && !row(agent)!.effective?.runtime_error)
    ?? inChain.find((agent) => !asking(agent)) ?? null;
  return { suggested, inChain, others };
}

/** The provider and model the agent would get on this machine; null when the machine offers none. */
export function newInstanceDefaults({ agentId, bridgeId, fleet, settings, capabilities }: {
  agentId: string;
  bridgeId: string;
  fleet?: TaskChainFleet;
  settings?: FleetSettings;
  capabilities: readonly BridgeCapability[];
}): FleetRuntime | null {
  const fits = (runtime: Partial<FleetRuntime> | undefined): FleetRuntime | null => {
    if (!runtime?.model) return null;
    const profile = runtime.provider_profile || runtime.provider;
    const found = capabilities.find((capability) => (capability.profile_id || capability.provider) === profile && capability.models.includes(runtime.model!));
    return found ? { provider: found.provider, provider_profile: found.profile_id || found.provider, model: runtime.model } : null;
  };
  const first = capabilities.find((capability) => capability.models.length);
  return (fleet?.effective?.bridge_id === bridgeId ? fits(fleet.effective) : null)
    ?? fits(settings?.overrides?.find((override) => override.agent_id === agentId)?.runtime)
    ?? fits(settings?.default_runtime)
    ?? (first ? { provider: first.provider, provider_profile: first.profile_id || first.provider, model: first.models[0] } : null);
}
