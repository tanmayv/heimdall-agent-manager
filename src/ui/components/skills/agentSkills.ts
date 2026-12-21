/**
 * The agent view's skill list (docs/plans/skills-catalog-and-usage.md §6.6; ticket T9),
 * as pure data shaping so `tests/ui_skills_usage_test.ts` covers it.
 *
 * `GET /api/v1/skill-effective` resolves built-in and catalog skills only: memory
 * skills also depend on the launching bridge and project, which an agent identity
 * does not fix. So the view merges in the owner's active skill memories that the
 * agent's own id and role template allow, and says when a project or bridge limit
 * still applies.
 */
import type { SkillEffective, SkillEffectiveEntry, SkillSource, SkillUsageReport } from '../../api/skillCatalog';
import { memorySkillSlug, scopePhrase, skillSourceLabel, type ScopeNamer } from './skillModel';

/** The fields of a normalised memory record this view reads (see api/memoryCatalog.ts). */
export interface AgentSkillMemory {
  memoryId: string;
  title?: string;
  status?: string;
  type?: string;
  agentIds: readonly string[];
  projectIds: readonly string[];
  templateIds: readonly string[];
  bridgeIds: readonly string[];
}

export type AgentSkillState = 'delivered' | 'excluded' | 'conditional';

export interface AgentSkillRow {
  slug: string;
  source: SkillSource;
  sourceLabel: string;
  /** Plain words for what decided the entry. */
  decidedBy: string;
  state: AgentSkillState;
  loads30d: number;
  title: string;
}

function capitalise(text: string): string {
  return text ? text[0].toUpperCase() + text.slice(1) : text;
}

/** Loads per slug from a `group_by=skill` report. */
export function loadsBySlug(report: SkillUsageReport | undefined): Map<string, number> {
  const map = new Map<string, number>();
  for (const row of report?.rows || []) if (row.key) map.set(row.key, (map.get(row.key) || 0) + row.loads);
  return map;
}

/** Whether a skill memory's agent and template lists allow this agent. */
export function memoryAppliesToAgent(memory: AgentSkillMemory, agentId: string, templateId: string): boolean {
  if (memory.type && memory.type !== 'skill') return false;
  if (memory.status && memory.status !== 'active') return false;
  if (memory.agentIds.length && !memory.agentIds.includes(agentId)) return false;
  if (memory.templateIds.length && !(templateId && memory.templateIds.includes(templateId))) return false;
  return true;
}

function catalogDecidedBy(entry: SkillEffectiveEntry, nameOf?: ScopeNamer): string {
  const where = scopePhrase(entry.install.scope_kind, entry.install.scope_id, nameOf);
  return entry.delivered ? `Installed for ${where}` : `Turned off for ${where}`;
}

function memoryDecidedBy(memory: AgentSkillMemory, nameOf?: ScopeNamer): { text: string; state: AgentSkillState } {
  const limits: string[] = [];
  if (memory.projectIds.length) {
    limits.push(`in project ${memory.projectIds.map((id) => (nameOf && nameOf('project', id)) || id).join(' or ')}`);
  }
  if (memory.bridgeIds.length) limits.push(`on bridge ${memory.bridgeIds.join(' or ')}`);
  if (limits.length) return { text: `Memory targeting: only ${limits.join(' and ')}`, state: 'conditional' };
  return { text: 'Memory targeting', state: 'delivered' };
}

/**
 * Catalog and memory skills first (by slug), then built-ins. Built-ins are always
 * delivered; catalog entries follow the deciding install (§2.4).
 */
export function agentSkillRows(
  effective: SkillEffective | undefined,
  memories: readonly AgentSkillMemory[],
  loads: ReadonlyMap<string, number>,
  agentId: string,
  templateId: string,
  nameOf?: ScopeNamer,
): AgentSkillRow[] {
  const added: AgentSkillRow[] = [];
  const builtins: AgentSkillRow[] = [];
  for (const entry of effective?.skills || []) {
    if (entry.source === 'builtin') {
      builtins.push({
        slug: entry.slug, source: 'builtin', sourceLabel: skillSourceLabel('builtin'), title: '',
        decidedBy: 'Ships with Heimdall', state: 'delivered', loads30d: loads.get(entry.slug) || 0,
      });
    } else {
      added.push({
        slug: entry.slug, source: entry.source, sourceLabel: skillSourceLabel(entry.source), title: '',
        decidedBy: capitalise(catalogDecidedBy(entry, nameOf)), state: entry.delivered ? 'delivered' : 'excluded',
        loads30d: loads.get(entry.slug) || 0,
      });
    }
  }
  const seen = new Set(added.map((row) => row.slug));
  for (const memory of memories) {
    if (!memoryAppliesToAgent(memory, agentId, templateId)) continue;
    const slug = memorySkillSlug(memory.memoryId);
    if (!slug || seen.has(slug)) continue;
    seen.add(slug);
    const decided = memoryDecidedBy(memory, nameOf);
    added.push({
      slug, source: 'memory', sourceLabel: skillSourceLabel('memory'), title: memory.title || '',
      decidedBy: decided.text, state: decided.state, loads30d: loads.get(slug) || 0,
    });
  }
  added.sort((a, b) => a.slug.localeCompare(b.slug));
  builtins.sort((a, b) => a.slug.localeCompare(b.slug));
  return [...added, ...builtins];
}

export const AGENT_SKILL_STATE_LABEL: Record<AgentSkillState, string> = {
  delivered: 'Delivered',
  excluded: 'Excluded',
  conditional: 'Depends on launch',
};
