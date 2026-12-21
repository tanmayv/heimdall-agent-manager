/**
 * Converting a memory skill into a catalog skill (docs/plans/skills-catalog-and-usage.md
 * §2.6, ticket T9): the targeting table, the dialog's pre-fill, and the request body.
 * Kept free of React so `tests/ui_skills_convert_test.ts` covers it.
 *
 * Memory targeting ANDs four lists; installs are single scopes that OR. The dialog
 * pre-fills the installs only when the two mean the same thing; otherwise the user
 * must choose the scopes, and the Hub refuses `keep_targeting` with 409
 * `targeting_not_convertible` so no client can widen a skill's reach silently.
 */
import type { SkillConvertWrite, SkillInstallScope, SkillInstallWrite } from '../../api/skillCatalog';
import { MEMORY_SKILL_PREFIX, slugify, validateSkillSlug } from './skillModel';

export interface MemoryTargeting {
  agentIds: readonly string[];
  projectIds: readonly string[];
  templateIds: readonly string[];
  bridgeIds: readonly string[];
}

export interface ConvertScope {
  scope_kind: SkillInstallScope;
  /** '' for global. */
  scope_id: string;
}

export type ConvertPlan =
  | { automatic: true; scopes: ConvertScope[] }
  | { automatic: false; reason: 'and' | 'bridge'; message: string };

export const CONVERT_AND_MESSAGE =
  'This memory reaches agents that match all of its targets at once (for example a project and a role template). Added skills are installed per scope and cannot say “A and B”, so choose where to install it.';
export const CONVERT_BRIDGE_MESSAGE =
  'This memory is limited to specific bridges. Added skills are not limited to a bridge, so choose where to install it.';

/** The §2.6 table. */
export function convertPlan(targeting: MemoryTargeting): ConvertPlan {
  if (targeting.bridgeIds.length > 0) return { automatic: false, reason: 'bridge', message: CONVERT_BRIDGE_MESSAGE };
  const dims = [targeting.agentIds, targeting.projectIds, targeting.templateIds].filter((list) => list.length > 0).length;
  if (dims > 1) return { automatic: false, reason: 'and', message: CONVERT_AND_MESSAGE };
  if (targeting.agentIds.length) return { automatic: true, scopes: targeting.agentIds.map((id) => ({ scope_kind: 'agent', scope_id: id })) };
  if (targeting.projectIds.length) return { automatic: true, scopes: targeting.projectIds.map((id) => ({ scope_kind: 'project', scope_id: id })) };
  if (targeting.templateIds.length) return { automatic: true, scopes: targeting.templateIds.map((id) => ({ scope_kind: 'template', scope_id: id })) };
  return { automatic: true, scopes: [{ scope_kind: 'global', scope_id: '' }] };
}

/** How the dialog opens: pre-filled for the automatic rows, an empty forced choice otherwise. */
export interface ConvertDialogState {
  /** 'keep': install exactly where the memory reached (keep_targeting). 'choose': the user's list. */
  mode: 'keep' | 'choose';
  scopes: ConvertScope[];
  /** False for AND-across-dimensions and bridge-limited memories. */
  canKeep: boolean;
}

export function initialConvertState(plan: ConvertPlan): ConvertDialogState {
  if (plan.automatic) return { mode: 'keep', scopes: plan.scopes.map((s) => ({ ...s })), canKeep: true };
  return { mode: 'choose', scopes: [], canKeep: false };
}

function scopeKey(scope: ConvertScope): string {
  return `${scope.scope_kind}|${scope.scope_kind === 'global' ? '' : scope.scope_id}`;
}

/** Add a scope once; a global scope makes every narrower one redundant and vice versa is kept. */
export function addConvertScope(scopes: readonly ConvertScope[], scope: ConvertScope): ConvertScope[] {
  const next = { scope_kind: scope.scope_kind, scope_id: scope.scope_kind === 'global' ? '' : scope.scope_id };
  if (next.scope_kind !== 'global' && !next.scope_id) return [...scopes];
  if (scopes.some((s) => scopeKey(s) === scopeKey(next))) return [...scopes];
  return [...scopes, next];
}

export function removeConvertScope(scopes: readonly ConvertScope[], scope: ConvertScope): ConvertScope[] {
  return scopes.filter((s) => scopeKey(s) !== scopeKey(scope));
}

/** A slug suggestion from the decrypted title, never with the reserved `mem-` prefix. */
export function suggestConvertSlug(title: string, memoryId: string): string {
  let slug = slugify(title);
  if (!slug) slug = slugify(memoryId.replace(/^mem[_-]/, 'skill-'));
  while (slug.startsWith(MEMORY_SKILL_PREFIX)) slug = slug.slice(MEMORY_SKILL_PREFIX.length);
  return slug || 'converted-skill';
}

/** '' when the dialog may submit, else the message to show. */
export function convertValidation(
  slug: string,
  state: ConvertDialogState,
  takenSlugs: ReadonlySet<string> = new Set(),
  builtinSlugs: ReadonlySet<string> = new Set(),
): string {
  const slugError = validateSkillSlug(slug, takenSlugs, builtinSlugs);
  if (slugError) return slugError;
  if (state.mode === 'keep' && !state.canKeep) return 'Choose where to install this skill.';
  if (state.mode === 'choose' && state.scopes.length === 0) return 'Choose at least one place to install this skill.';
  return '';
}

/**
 * The wire body. The request always carries the explicit install list (§2.6);
 * `keep_targeting` is set only when the user kept the pre-filled targeting.
 */
export function convertRequestBody(slug: string, state: ConvertDialogState): SkillConvertWrite {
  const installs: SkillInstallWrite[] = state.scopes.map((scope) => ({
    slug,
    scope_kind: scope.scope_kind,
    scope_id: scope.scope_kind === 'global' ? '' : scope.scope_id,
    enabled: true,
    pinned_revision: 0,
  }));
  return { slug, keep_targeting: state.mode === 'keep' && state.canKeep, installs };
}

/** The memory's current targeting in words, for the dialog. */
export function targetingSummary(targeting: MemoryTargeting, nameOf?: (kind: 'agent' | 'project' | 'template', id: string) => string): string {
  const name = (kind: 'agent' | 'project' | 'template', id: string) => (nameOf && nameOf(kind, id)) || id;
  const parts: string[] = [];
  if (targeting.agentIds.length) parts.push(`agents ${targeting.agentIds.map((id) => name('agent', id)).join(' or ')}`);
  if (targeting.projectIds.length) parts.push(`projects ${targeting.projectIds.map((id) => name('project', id)).join(' or ')}`);
  if (targeting.templateIds.length) parts.push(`role templates ${targeting.templateIds.map((id) => name('template', id)).join(' or ')}`);
  if (targeting.bridgeIds.length) parts.push(`bridges ${targeting.bridgeIds.join(' or ')}`);
  if (parts.length === 0) return 'All agents.';
  const sentence = parts.join(', and ');
  return `Agents matching ${sentence}.`;
}
