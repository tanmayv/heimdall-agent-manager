/** Shared runtime selection for instance and conversation creation.
 * Keep an omitted project distinct from an explicitly empty project on the wire.
 */
export interface RuntimeSelection {
  bridgeId?: string;
  provider?: string;
  providerProfile?: string;
  model?: string;
  projectId?: string;
  chainId?: string;
  /** A Provider Group (REQ-PG-6): the Hub picks provider/profile/model from its entries. */
  providerGroupId?: string;
  /** Optional strategy override for the group ('' = the group's own strategy). */
  providerGroupStrategy?: string;
}

export interface RuntimePayload {
  bridge_id?: string;
  provider?: string;
  provider_profile?: string;
  model?: string;
  project_id?: string;
  chain_id?: string;
  provider_group_id?: string;
  provider_group_strategy?: string;
}

export interface CreateAgentInstanceArgs extends RuntimeSelection {
  agentId: string;
  displayName?: string;
}

export function buildRuntimePayload(selection: RuntimeSelection): RuntimePayload {
  return {
    ...(selection.bridgeId !== undefined ? { bridge_id: selection.bridgeId } : {}),
    ...(selection.provider !== undefined ? { provider: selection.provider } : {}),
    ...(selection.providerProfile !== undefined ? { provider_profile: selection.providerProfile } : {}),
    ...(selection.model !== undefined ? { model: selection.model } : {}),
    ...(selection.projectId !== undefined ? { project_id: selection.projectId } : {}),
    ...(selection.chainId !== undefined ? { chain_id: selection.chainId } : {}),
    ...(selection.providerGroupId ? { provider_group_id: selection.providerGroupId } : {}),
    ...(selection.providerGroupId && selection.providerGroupStrategy ? { provider_group_strategy: selection.providerGroupStrategy } : {}),
  };
}
