import type { LaunchRuntime } from '../../../api/endpoints/conversationLaunch';
import type { BridgeCapability } from '../../../api/endpoints/bridgeSupport';
import type { RuntimeSelection } from '../useRuntimeProviderModels';

/** A selection as the hub remembers it for its machine; null when it names nothing to launch. */
export function launchRuntimeOf(s: RuntimeSelection): LaunchRuntime | null {
  if (!s.bridgeId || (!s.providerGroupId && (!s.provider || !s.model))) return null;
  return {
    bridge_id: s.bridgeId, provider: s.provider, provider_profile: s.providerProfile || '', model: s.model,
    provider_group_id: s.providerGroupId || '', provider_group_strategy: s.providerGroupStrategy || '',
  };
}

export function sameLaunchRuntime(a: LaunchRuntime | null | undefined, b: LaunchRuntime | null | undefined): boolean {
  if (!a || !b) return a === b;
  const key = (r: LaunchRuntime) => JSON.stringify([r.bridge_id, r.provider, r.provider_profile || r.provider, r.model, r.provider_group_id || '', r.provider_group_strategy || '']);
  return key(a) === key(b);
}

/**
 * What a machine starts with: the group, provider and model last used on it while
 * it still offers them, else its first provider and that provider's first model.
 */
export function startingRuntime(
  bridgeId: string, capabilities: readonly BridgeCapability[], remembered: LaunchRuntime | undefined, groupIds: readonly string[],
): RuntimeSelection {
  const last = remembered?.bridge_id === bridgeId ? remembered : undefined;
  const lastProfile = last ? last.provider_profile || last.provider : '';
  const offered = last && capabilities.find(c => c.provider === last.provider && (c.profile_id || c.provider) === lastProfile);
  const cap = offered || capabilities[0];
  const profile = cap?.profile_id || cap?.provider || '';
  return {
    bridgeId, provider: cap?.provider || '', model: offered && offered.models.includes(last!.model) ? last!.model : cap?.models[0] || '',
    ...(cap && profile !== cap.provider ? { providerProfile: profile } : {}),
    ...(last?.provider_group_id && groupIds.includes(last.provider_group_id)
      ? { providerGroupId: last.provider_group_id, providerGroupStrategy: last.provider_group_strategy || '' } : {}),
  };
}
