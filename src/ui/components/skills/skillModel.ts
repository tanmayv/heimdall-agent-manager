/**
 * Pure helpers for the Skills section (docs/plans/skills-catalog-and-usage.md §6):
 * list URL state, tabs and filters, the plain-words install summary, slug rules,
 * limits and routes. Kept free of React so `tests/ui_skills_model_test.ts` covers it.
 */
import type { ScopeCatalog } from '@ui';
import { buildRouteHash } from '../../utils/appLocation';
import {
  SKILL_BODY_MAX_BYTES,
  SKILL_FILES_MAX,
  SKILL_FILES_MAX_BYTES,
  SKILL_SLUG_MAX,
  isSkillSlug,
  type SkillFile,
  type SkillInstall,
  type SkillInstallScope,
  type SkillSource,
  type SkillSummary,
} from '../../api/skillCatalog';

/* ------------------------------------------------------------------ *
 * Sources and read-only rules
 * ------------------------------------------------------------------ */

export const SKILL_SOURCE_LABEL: Record<SkillSource, string> = {
  builtin: 'Built-in',
  memory: 'From memory',
  user: 'Added',
  imported: 'Imported',
};

export function skillSourceLabel(source: string): string {
  return SKILL_SOURCE_LABEL[source as SkillSource] || source || 'Added';
}

/**
 * Built-in skills ship with Heimdall and memory skills belong to the Memory section,
 * so neither can be edited, installed or archived here (REQ-SKILL-8, §3.2). A catalog
 * skill converted FROM a memory has `source = memory` but its own `skill_id`, and is
 * an ordinary catalog skill.
 */
export function isSkillReadOnly(row: { source?: string; skill_id?: string } | null | undefined): boolean {
  if (!row) return true;
  if (row.source === 'builtin') return true;
  return row.source === 'memory' && !row.skill_id;
}

/** True for a memory-backed skill row (not a converted catalog skill). */
export function isMemorySkill(row: { source?: string; skill_id?: string } | null | undefined): boolean {
  return Boolean(row && row.source === 'memory' && !row.skill_id);
}

/* ------------------------------------------------------------------ *
 * Tabs and URL state (§6.2)
 * ------------------------------------------------------------------ */

export type SkillTab = 'all' | 'installed' | 'builtin' | 'memory' | 'archived';

export const SKILL_TABS: { value: SkillTab; label: string }[] = [
  { value: 'all', label: 'All' },
  { value: 'installed', label: 'Installed' },
  { value: 'builtin', label: 'Built-in' },
  { value: 'memory', label: 'From memory' },
  { value: 'archived', label: 'Archived' },
];

export const SKILL_FILTER_SOURCES: SkillSource[] = ['builtin', 'memory', 'user', 'imported'];

export interface SkillListUrlState {
  tab: SkillTab;
  q: string;
  source: SkillSource | '';
  project: string;
  template: string;
  agent: string;
  /** Provider filter (T9): skills agents on this provider have loaded, from the usage API. */
  provider: string;
}

export const EMPTY_SKILL_LIST_STATE: SkillListUrlState = {
  tab: 'all',
  q: '',
  source: '',
  project: '',
  template: '',
  agent: '',
  provider: '',
};

export function parseSkillListUrl(search: string): SkillListUrlState {
  const params = new URLSearchParams(search.startsWith('?') ? search.slice(1) : search);
  const tab = String(params.get('tab') || '');
  const source = String(params.get('source') || '');
  return {
    tab: (SKILL_TABS.some((entry) => entry.value === tab) ? tab : 'all') as SkillTab,
    q: String(params.get('q') || ''),
    source: ((SKILL_FILTER_SOURCES as string[]).includes(source) ? source : '') as SkillSource | '',
    project: String(params.get('project') || ''),
    template: String(params.get('template') || ''),
    agent: String(params.get('agent') || ''),
    provider: String(params.get('provider') || ''),
  };
}

/** Serialises list state, omitting every param at its default. */
export function skillListSearch(state: SkillListUrlState): string {
  const params = new URLSearchParams();
  if (state.tab && state.tab !== 'all') params.set('tab', state.tab);
  if (state.q) params.set('q', state.q);
  if (state.source) params.set('source', state.source);
  if (state.project) params.set('project', state.project);
  if (state.template) params.set('template', state.template);
  if (state.agent) params.set('agent', state.agent);
  if (state.provider) params.set('provider', state.provider);
  const query = params.toString();
  return query ? `?${query}` : '';
}

export function activeSkillFilterCount(state: SkillListUrlState): number {
  return [state.source, state.project, state.template, state.agent, state.provider].filter(Boolean).length;
}

/** Which rows a tab shows. "All" is everything that is not archived. */
export function skillMatchesTab(row: SkillSummary, tab: SkillTab): boolean {
  const archived = row.status === 'archived';
  switch (tab) {
    case 'archived':
      return archived;
    case 'installed':
      // A catalog skill with at least one enabled install. Built-ins are always
      // delivered and memory skills follow their memory, so neither is "installed".
      return !archived && !isSkillReadOnly(row) && row.installs_enabled > 0;
    case 'builtin':
      return row.source === 'builtin';
    case 'memory':
      return !archived && row.source === 'memory';
    default:
      return !archived;
  }
}

/**
 * Scope filter: a skill reaches the chosen project, role template or agent when an
 * ENABLED install names that target or all agents. Built-ins reach every agent. A
 * memory skill's targeting is owned by the Memory page and not part of the list
 * row, so memory skills never match a scope filter.
 */
export function skillMatchesScope(row: SkillSummary, installs: readonly SkillInstall[], state: SkillListUrlState): boolean {
  const targets: { kind: SkillInstallScope; id: string }[] = [];
  if (state.project) targets.push({ kind: 'project', id: state.project });
  if (state.template) targets.push({ kind: 'template', id: state.template });
  if (state.agent) targets.push({ kind: 'agent', id: state.agent });
  if (targets.length === 0) return true;
  if (row.source === 'builtin') return true;
  if (isMemorySkill(row)) return false;
  const mine = installs.filter((install) => install.enabled && (install.slug === row.slug || (row.skill_id && install.skill_id === row.skill_id)));
  if (mine.some((install) => install.scope_kind === 'global')) return true;
  return targets.every((target) => mine.some((install) => install.scope_kind === target.kind && install.scope_id === target.id));
}

/** Case-insensitive search over the (decrypted) slug, title and description. */
export function skillMatchesQuery(row: { slug: string; title?: string; description?: string }, query: string): boolean {
  const needle = query.trim().toLowerCase();
  if (!needle) return true;
  return [row.slug, row.title || '', row.description || ''].some((value) => value.toLowerCase().includes(needle));
}

/**
 * `providerSlugs` is the set of slugs agents on `state.provider` have loaded (from
 * `GET /api/v1/skill-usage?group_by=skill&provider=`). While it is still loading
 * (undefined) the provider filter matches nothing rather than everything.
 */
export function filterSkills(
  rows: readonly SkillSummary[],
  installs: readonly SkillInstall[],
  state: SkillListUrlState,
  providerSlugs?: ReadonlySet<string>,
): SkillSummary[] {
  return rows.filter((row) =>
    skillMatchesTab(row, state.tab)
    && (!state.source || row.source === state.source)
    && (!state.provider || Boolean(providerSlugs?.has(row.slug)))
    && skillMatchesScope(row, installs, state)
    && skillMatchesQuery(row, state.q));
}

/** Installs grouped by slug, for the cards and the summary sentence. */
export function installsBySlug(installs: readonly SkillInstall[]): Map<string, SkillInstall[]> {
  const map = new Map<string, SkillInstall[]>();
  for (const install of installs) {
    const list = map.get(install.slug) || [];
    list.push(install);
    map.set(install.slug, list);
  }
  return map;
}

/* ------------------------------------------------------------------ *
 * Install summary sentence (§6.3)
 * ------------------------------------------------------------------ */

/** Resolves a scope id to a display name; return '' when unknown. */
export type ScopeNamer = (kind: Exclude<SkillInstallScope, 'global'>, id: string) => string;

/** Resolve install targets to names through the shared scope catalog (`useMemoryScopeCatalog`). */
export function scopeNamerFor(catalog: ScopeCatalog): ScopeNamer {
  return (kind, id) => {
    const dim = kind === 'project' ? catalog.projectIds : kind === 'template' ? catalog.templateIds : catalog.agentIds;
    return dim.byId.get(id) || '';
  };
}

const SPECIFICITY: Record<SkillInstallScope, number> = { global: 0, project: 1, template: 2, agent: 3 };

export function scopePhrase(kind: SkillInstallScope, id: string, nameOf?: ScopeNamer): string {
  if (kind === 'global') return 'all agents';
  const name = (nameOf && nameOf(kind, id)) || id;
  if (kind === 'project') return `agents in the ${name} project`;
  if (kind === 'template') return `agents using the ${name} template`;
  return `agent ${name}`;
}

function joinWords(parts: string[], conjunction: 'and' | 'or'): string {
  if (parts.length <= 1) return parts.join('');
  return `${parts.slice(0, -1).join(', ')} ${conjunction} ${parts[parts.length - 1]}`;
}

function capitalise(text: string): string {
  return text ? text[0].toUpperCase() + text.slice(1) : text;
}

/**
 * States in plain words who gets a skill. Installs are OR-ed and the most specific
 * wins (§2.4), so a disabled narrower install reads as an exception:
 * "All agents, except agents using the reviewer template".
 */
export function installSummarySentence(installs: readonly SkillInstall[], nameOf?: ScopeNamer): string {
  if (installs.length === 0) return 'Not installed. No agent receives this skill.';
  const sorted = [...installs].sort((a, b) => SPECIFICITY[a.scope_kind] - SPECIFICITY[b.scope_kind] || a.scope_id.localeCompare(b.scope_id));
  const enabled = sorted.filter((install) => install.enabled);
  const disabled = sorted.filter((install) => !install.enabled);
  if (enabled.length === 0) return 'Installed but turned off everywhere. No agent receives this skill.';
  const broadest = SPECIFICITY[enabled[0].scope_kind];
  const included = enabled.some((install) => install.scope_kind === 'global')
    ? ['all agents']
    : enabled.map((install) => scopePhrase(install.scope_kind, install.scope_id, nameOf));
  // Only an exclusion narrower than some inclusion changes the result.
  const excluded = disabled
    .filter((install) => SPECIFICITY[install.scope_kind] > broadest)
    .map((install) => scopePhrase(install.scope_kind, install.scope_id, nameOf));
  const head = capitalise(joinWords(included, 'and'));
  return excluded.length ? `${head}, except ${joinWords(excluded, 'and')}` : head;
}

/* ------------------------------------------------------------------ *
 * Slug, limits and form validation (§2.2, §2.5, §6.4)
 * ------------------------------------------------------------------ */

export const MEMORY_SKILL_PREFIX = 'mem-';

/**
 * The slug of a memory-backed skill, mirroring `domain.skill_memory_slug`: the
 * lower-cased memory id with a-z and 0-9 kept, runs of `-`, `_`, space, `.`, `/`
 * and `:` turned into one `-`, anything else dropped, and dashes trimmed
 * (`mem_18eb…` → `mem-18eb…`).
 */
export function memorySkillSlug(memoryId: string): string {
  let out = '';
  let lastDash = false;
  for (const ch of String(memoryId || '').trim().toLowerCase()) {
    if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')) {
      out += ch;
      lastDash = false;
    } else if ('-_ ./:'.includes(ch)) {
      if (!lastDash) out += '-';
      lastDash = true;
    }
  }
  return out.replace(/^-+|-+$/g, '');
}

/** '' when the name is acceptable, else the message shown under the field. */
export function validateSkillSlug(slug: string, takenSlugs: ReadonlySet<string> = new Set(), builtinSlugs: ReadonlySet<string> = new Set()): string {
  if (!slug) return 'Choose a name for this skill.';
  if (slug.length > SKILL_SLUG_MAX) return `Use at most ${SKILL_SLUG_MAX} characters.`;
  if (!isSkillSlug(slug)) return 'Use lowercase letters, digits and hyphens only.';
  if (slug.startsWith(MEMORY_SKILL_PREFIX)) return 'Names starting with “mem-” are reserved for memory skills.';
  if (builtinSlugs.has(slug)) return 'That name belongs to a built-in skill.';
  if (takenSlugs.has(slug)) return 'A skill with this name already exists.';
  return '';
}

/** Turn any name (a frontmatter `name`, a folder) into a slug candidate. */
export function slugify(value: string): string {
  return String(value || '')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, SKILL_SLUG_MAX)
    .replace(/-+$/g, '');
}

export function utf8Bytes(value: string): number {
  return new TextEncoder().encode(value).length;
}

/** Every limit the body and extra files break, in words. Empty when within limits. */
export function skillLimitErrors(body: string, files: readonly SkillFile[]): string[] {
  const errors: string[] = [];
  if (utf8Bytes(body) > SKILL_BODY_MAX_BYTES) errors.push(`The SKILL.md body is over ${SKILL_BODY_MAX_BYTES / 1024} KiB.`);
  if (files.length > SKILL_FILES_MAX) errors.push(`A skill can carry at most ${SKILL_FILES_MAX} extra files (this one has ${files.length}).`);
  const total = files.reduce((sum, file) => sum + utf8Bytes(file.content), 0);
  if (total > SKILL_FILES_MAX_BYTES) errors.push(`Extra files add up to more than ${SKILL_FILES_MAX_BYTES / (1024 * 1024)} MiB.`);
  return errors;
}

/** '' when a relative extra-file path is acceptable, else why not. */
export function validateSkillFilePath(path: string): string {
  if (!path) return 'Give the file a path.';
  if (path.startsWith('/') || /^[A-Za-z]:/.test(path)) return 'Use a path relative to the skill folder.';
  if (path.includes('\\')) return 'Use forward slashes in paths.';
  const segments = path.split('/');
  if (segments.some((segment) => segment === '' || segment === '.' || segment === '..')) return 'Paths cannot contain empty, “.” or “..” parts.';
  if (path === 'SKILL.md' || path.toLowerCase() === 'skill.md') return 'SKILL.md is the body; use another name.';
  return '';
}

/* ------------------------------------------------------------------ *
 * Routes (§6.1)
 * ------------------------------------------------------------------ */

export const SKILLS_PATH = '/skills';

export type SkillDetailTab = 'overview' | 'installs' | 'usage' | 'revisions';
export const SKILL_DETAIL_TABS: { value: SkillDetailTab; label: string }[] = [
  { value: 'overview', label: 'Overview' },
  { value: 'installs', label: 'Installs' },
  { value: 'usage', label: 'Usage' },
  { value: 'revisions', label: 'Revisions' },
];

/** Built-in and memory skills have no installs or revisions, but their usage is shown. */
export function detailTabsFor(row: { source?: string; skill_id?: string } | null | undefined) {
  if (!isSkillReadOnly(row)) return SKILL_DETAIL_TABS;
  return SKILL_DETAIL_TABS.filter((entry) => entry.value === 'overview' || entry.value === 'usage');
}

export function skillListHref(state?: SkillListUrlState): string {
  return buildRouteHash(SKILLS_PATH, state ? skillListSearch(state) : '');
}

export function skillDetailHref(slug: string, tab?: SkillDetailTab): string {
  return buildRouteHash(`${SKILLS_PATH}/${encodeURIComponent(slug)}`, tab && tab !== 'overview' ? `tab=${tab}` : '');
}

export function skillEditHref(slug: string): string {
  return buildRouteHash(`${SKILLS_PATH}/${encodeURIComponent(slug)}/edit`, '');
}

export function skillNewHref(importMode = false): string {
  return buildRouteHash(`${SKILLS_PATH}/new`, importMode ? 'import=1' : '');
}

export function memoryHrefForSkill(row: { source_ref?: string }): string {
  return buildRouteHash(`/memory/${encodeURIComponent(String(row.source_ref || ''))}`, '');
}

/** Route parsing for the shell: `/skills/new`, `/skills/:slug/edit`, `/skills/:slug`. */
export type SkillRoute =
  | { kind: 'list' }
  | { kind: 'new' }
  | { kind: 'edit'; slug: string }
  | { kind: 'detail'; slug: string };

export function parseSkillRoute(path: string): SkillRoute | null {
  if (path === SKILLS_PATH) return { kind: 'list' };
  if (!path.startsWith(`${SKILLS_PATH}/`)) return null;
  const rest = path.slice(SKILLS_PATH.length + 1);
  if (rest === 'new') return { kind: 'new' };
  if (rest.endsWith('/edit')) return { kind: 'edit', slug: safeDecode(rest.slice(0, -'/edit'.length)) };
  return rest ? { kind: 'detail', slug: safeDecode(rest) } : { kind: 'list' };
}

function safeDecode(value: string): string {
  try {
    return decodeURIComponent(value);
  } catch {
    return value;
  }
}

export function navigateTo(href: string): void {
  window.location.hash = href.startsWith('#') ? href.slice(1) : href;
}

/** Rewrite the list's query in place (tabs, filters and search never push history). */
export function replaceSkillListSearch(state: SkillListUrlState): void {
  window.history.replaceState(window.history.state, '', skillListHref(state));
}

/* ------------------------------------------------------------------ *
 * Time
 * ------------------------------------------------------------------ */

export function formatSkillDate(value?: string): string {
  if (!value) return '—';
  const ms = Date.parse(value);
  if (!Number.isFinite(ms)) return value;
  return new Date(ms).toLocaleString();
}
