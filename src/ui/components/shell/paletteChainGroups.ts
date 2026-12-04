import type { ChainListItem, ChainProjectGroup } from '../../api/endpoints/tasks';

export function mergePaletteChainGroups(palettePreviewGroups: ChainProjectGroup[], sidebarChains: ChainListItem[]): ChainProjectGroup[] {
  const chains = new Map<string, ChainListItem>();
  for (const group of palettePreviewGroups) {
    for (const chain of group.chains) chains.set(chain.chainId, {
      ...chain, projectId: chain.projectId || group.projectId, projectName: chain.projectName || group.projectName,
    });
  }
  for (const chain of sidebarChains) {
    const preview = chains.get(chain.chainId);
    // Grouped rows carry current display fields, not the full palette record.
    // Keep preview metadata rather than overwriting it with normalized defaults.
    chains.set(chain.chainId, preview ? {
      ...preview,
      title: chain.title,
      status: chain.status,
      updatedAt: chain.updatedAt,
      projectId: chain.projectId,
      projectName: chain.projectName,
      coordinatorAgentInstanceId: chain.coordinatorAgentInstanceId || preview.coordinatorAgentInstanceId,
    } : chain);
  }
  const groups = new Map<string, ChainProjectGroup>();
  for (const chain of chains.values()) {
    let group = groups.get(chain.projectId);
    if (!group) {
      group = { projectId: chain.projectId, projectName: chain.projectName || '', chains: [], chainTotal: 0, hasMore: false, nextCursor: '' };
      groups.set(chain.projectId, group);
    }
    group.chains.push(chain);
    group.chainTotal++;
  }
  return [...groups.values()];
}
