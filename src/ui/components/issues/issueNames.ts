/**
 * Names for the ids an issue carries: who reported it (`created_by`, usually an
 * `inst_` or `agt_` id) and what it is scoped to (`target_id`: a project,
 * agent or bridge id). Each falls back to the raw id only when no name is known.
 */
import { useMemoryScopeCatalog, type ScopeCatalog } from '@ui';
import { useFetchAgentInstanceQuery } from '../../api/endpoints/agents';

/** The name of an issue's scope target, or the id when the catalog has no name for it. */
export function issueTargetName(scopeType: string, targetId: string, catalog: ScopeCatalog): string {
  const id = String(targetId || '').trim();
  if (!id) return '';
  const s = String(scopeType || '').trim().toLowerCase();
  const map =
    s === 'project' ? catalog.projectIds.byId
    : s === 'agent' || s === 'agent_id' ? catalog.agentIds.byId
    : s === 'bridge' || s === 'bridge_id' ? catalog.bridgeIds.byId
    : null;
  return map?.get(id) || id;
}

/**
 * The name of whoever reported an issue. An `agt_` id is named from the agent
 * catalog; an `inst_` id after its durable agent (from `instance`, when it has
 * been looked up), then the instance's own display name. Anything else, such
 * as a user name, is shown as it is.
 */
export function issueActorName(actorId: string, catalog: ScopeCatalog, instance?: any): string {
  const id = String(actorId || '').trim();
  if (!id) return '';
  if (id.startsWith('agt_')) return catalog.agentIds.byId.get(id) || id;
  if (id.startsWith('inst_')) {
    const agentId = String(instance?.agent_id || instance?.agentId || '').trim();
    const agentName = agentId ? catalog.agentIds.byId.get(agentId) : '';
    if (agentName) return agentName;
    const display = String(instance?.display_name || instance?.displayName || '').trim();
    return display || id;
  }
  return id;
}

/** issueActorName() with the instance looked up (one cached query per distinct `inst_` id). */
export function useIssueActorName(actorId: string, catalog: ScopeCatalog): string {
  const id = String(actorId || '').trim();
  const { data } = useFetchAgentInstanceQuery({ instanceId: id }, { skip: !id.startsWith('inst_') });
  return issueActorName(id, catalog, data?.instance);
}

/** Both names for one issue, for the card and the detail page. */
export function useIssueNames(issue: any): { actor: string; target: string } {
  const catalog = useMemoryScopeCatalog();
  const scopeType = String(issue?.scope_type || issue?.scopeType || 'global');
  const targetId = String(issue?.target_id || issue?.targetId || '');
  const createdBy = String(issue?.created_by || issue?.createdBy || '');
  const actor = useIssueActorName(createdBy, catalog);
  return { actor, target: issueTargetName(scopeType, targetId, catalog) };
}
