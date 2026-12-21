// Skills section model (docs/plans/skills-catalog-and-usage.md §6.2-§6.4, ticket T8):
// URL state, tabs and filters, the install summary sentence, slug and limit rules,
// and route parsing.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_skills_model_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';

import type { SkillInstall, SkillSummary } from '../src/ui/api/skillCatalog.ts';
import {
  EMPTY_SKILL_LIST_STATE,
  activeSkillFilterCount,
  filterSkills,
  installSummarySentence,
  installsBySlug,
  isSkillReadOnly,
  parseSkillListUrl,
  parseSkillRoute,
  skillDetailHref,
  skillLimitErrors,
  skillListSearch,
  skillMatchesQuery,
  skillNewHref,
  slugify,
  validateSkillFilePath,
  validateSkillSlug,
  type ScopeNamer,
} from '../src/ui/components/skills/skillModel.ts';
import { normalizeSkillDetail } from '../src/ui/api/endpoints/skills.ts';

test('skill detail keeps per-bridge delivery status and drops unknown skip reasons (T7)', () => {
  const detail = normalizeSkillDetail({
    slug: 'pdf-tools',
    deliveries: [
      { bridge_id: 'brg_1', delivered: 2, skipped: 0, revision: 3, last_reported_at: '2026-12-21T10:00:00Z', reason: '' },
      { bridge_id: 'brg_2', delivered: 0, skipped: 1, revision: 0, last_reported_at: '2026-12-21T09:00:00Z', reason: 'vault_locked' },
      { bridge_id: 'brg_3', skipped: 1, reason: 'bogus' },
    ],
  });
  assert.deepEqual(detail.deliveries.map((d) => [d.bridge_id, d.delivered, d.skipped, d.revision, d.reason]), [
    ['brg_1', 2, 0, 3, ''],
    ['brg_2', 0, 1, 0, 'vault_locked'],
    ['brg_3', 0, 1, 0, ''],
  ]);
  assert.deepEqual(normalizeSkillDetail({ slug: 'agent-memory' }).deliveries, []);
});

function row(partial: Partial<SkillSummary> & { slug: string }): SkillSummary {
  return {
    skill_id: '',
    source: 'user',
    source_ref: '',
    status: 'active',
    title: '',
    description: '',
    revision: 1,
    installs_total: 0,
    installs_enabled: 0,
    loads_30d: 0,
    last_used_at: '',
    ...partial,
  };
}

function install(partial: Partial<SkillInstall> & { slug: string; scope_kind: SkillInstall['scope_kind'] }): SkillInstall {
  return {
    install_id: `ski_${partial.slug}_${partial.scope_kind}_${partial.scope_id || ''}`,
    skill_id: `skl_${partial.slug}`,
    scope_id: '',
    enabled: true,
    pinned_revision: 0,
    created_at: '',
    updated_at: '',
    ...partial,
  };
}

const names: ScopeNamer = (kind, id) => ({ 'project:p1': 'heimdall', 'template:t1': 'reviewer', 'agent:a1': 'Ada' } as Record<string, string>)[`${kind}:${id}`] || '';

test('list URL state round-trips and omits defaults', () => {
  assert.deepEqual(parseSkillListUrl(''), EMPTY_SKILL_LIST_STATE);
  assert.equal(skillListSearch(EMPTY_SKILL_LIST_STATE), '');
  const state = { tab: 'installed', q: 'pdf tools', source: 'imported', project: 'p1', template: 't1', agent: 'a1', provider: 'claude' } as const;
  const search = skillListSearch(state);
  assert.equal(search, '?tab=installed&q=pdf+tools&source=imported&project=p1&template=t1&agent=a1&provider=claude');
  assert.deepEqual(parseSkillListUrl(search), state);
  // Unknown values fall back to defaults instead of producing an impossible state.
  assert.deepEqual(parseSkillListUrl('?tab=nope&source=bogus'), EMPTY_SKILL_LIST_STATE);
  assert.equal(activeSkillFilterCount(state), 5);
  assert.equal(activeSkillFilterCount(EMPTY_SKILL_LIST_STATE), 0);
});

test('tabs: All hides archived; Installed is catalog skills with an enabled install', () => {
  const rows = [
    row({ slug: 'agent-memory', source: 'builtin', revision: 0 }),
    row({ slug: 'mem-123', source: 'memory', source_ref: 'mem_123' }),
    row({ slug: 'converted', source: 'memory', skill_id: 'skl_c', installs_enabled: 1 }),
    row({ slug: 'pdf', skill_id: 'skl_pdf', installs_enabled: 1, installs_total: 1 }),
    row({ slug: 'draft', skill_id: 'skl_draft' }),
    row({ slug: 'old', skill_id: 'skl_old', status: 'archived', installs_enabled: 1 }),
  ];
  const slugs = (tab: string) => filterSkills(rows, [], { ...EMPTY_SKILL_LIST_STATE, tab: tab as any }).map((r) => r.slug);
  assert.deepEqual(slugs('all'), ['agent-memory', 'mem-123', 'converted', 'pdf', 'draft']);
  assert.deepEqual(slugs('installed'), ['converted', 'pdf']);
  assert.deepEqual(slugs('builtin'), ['agent-memory']);
  assert.deepEqual(slugs('memory'), ['mem-123', 'converted']);
  assert.deepEqual(slugs('archived'), ['old']);
  assert.deepEqual(filterSkills(rows, [], { ...EMPTY_SKILL_LIST_STATE, source: 'builtin' }).map((r) => r.slug), ['agent-memory']);
});

test('read-only: built-in and memory-backed skills, not converted catalog skills', () => {
  assert.equal(isSkillReadOnly({ source: 'builtin' }), true);
  assert.equal(isSkillReadOnly({ source: 'memory', skill_id: '' }), true);
  assert.equal(isSkillReadOnly({ source: 'memory', skill_id: 'skl_1' }), false);
  assert.equal(isSkillReadOnly({ source: 'user', skill_id: 'skl_2' }), false);
  assert.equal(isSkillReadOnly(null), true);
});

test('scope filter matches enabled installs at the target or for all agents', () => {
  const rows = [
    row({ slug: 'agent-memory', source: 'builtin' }),
    row({ slug: 'mem-1', source: 'memory' }),
    row({ slug: 'everyone', skill_id: 'skl_everyone' }),
    row({ slug: 'for-p1', skill_id: 'skl_for-p1' }),
    row({ slug: 'off-p1', skill_id: 'skl_off-p1' }),
    row({ slug: 'for-t1', skill_id: 'skl_for-t1' }),
  ];
  const installs = [
    install({ slug: 'everyone', scope_kind: 'global' }),
    install({ slug: 'for-p1', scope_kind: 'project', scope_id: 'p1' }),
    install({ slug: 'off-p1', scope_kind: 'project', scope_id: 'p1', enabled: false }),
    install({ slug: 'for-t1', scope_kind: 'template', scope_id: 't1' }),
  ];
  const pick = (patch: object) => filterSkills(rows, installs, { ...EMPTY_SKILL_LIST_STATE, ...patch }).map((r) => r.slug);
  assert.deepEqual(pick({ project: 'p1' }), ['agent-memory', 'everyone', 'for-p1']);
  assert.deepEqual(pick({ template: 't1' }), ['agent-memory', 'everyone', 'for-t1']);
  assert.deepEqual(pick({ project: 'p2' }), ['agent-memory', 'everyone']);
  // Two dimensions: a skill must reach both (or everyone).
  assert.deepEqual(pick({ project: 'p1', template: 't1' }), ['agent-memory', 'everyone']);
  assert.equal(installsBySlug(installs).get('for-p1')?.length, 1);
});

test('search runs over the decrypted slug, title and description', () => {
  const r = { slug: 'pdf-tools', title: 'PDF helpers', description: 'Use when reading invoices' };
  assert.equal(skillMatchesQuery(r, ''), true);
  assert.equal(skillMatchesQuery(r, 'PDF-TO'), true);
  assert.equal(skillMatchesQuery(r, 'helpers'), true);
  assert.equal(skillMatchesQuery(r, 'invoices'), true);
  assert.equal(skillMatchesQuery(r, 'spreadsheet'), false);
});

test('install summary sentence states the result in plain words', () => {
  assert.equal(installSummarySentence([], names), 'Not installed. No agent receives this skill.');
  assert.equal(installSummarySentence([install({ slug: 's', scope_kind: 'global' })], names), 'All agents');
  assert.equal(
    installSummarySentence([
      install({ slug: 's', scope_kind: 'global' }),
      install({ slug: 's', scope_kind: 'template', scope_id: 't1', enabled: false }),
    ], names),
    'All agents, except agents using the reviewer template',
  );
  assert.equal(
    installSummarySentence([
      install({ slug: 's', scope_kind: 'agent', scope_id: 'a1' }),
      install({ slug: 's', scope_kind: 'project', scope_id: 'p1' }),
    ], names),
    'Agents in the heimdall project and agent Ada',
  );
  assert.equal(
    installSummarySentence([
      install({ slug: 's', scope_kind: 'project', scope_id: 'p1' }),
      install({ slug: 's', scope_kind: 'agent', scope_id: 'a1', enabled: false }),
      install({ slug: 's', scope_kind: 'agent', scope_id: 'a9', enabled: false }),
    ], names),
    'Agents in the heimdall project, except agent Ada and agent a9',
  );
  // An exclusion broader than every inclusion changes nothing and is not mentioned.
  assert.equal(
    installSummarySentence([
      install({ slug: 's', scope_kind: 'global', enabled: false }),
      install({ slug: 's', scope_kind: 'agent', scope_id: 'a1' }),
    ], names),
    'Agent Ada',
  );
  assert.equal(
    installSummarySentence([install({ slug: 's', scope_kind: 'global', enabled: false })], names),
    'Installed but turned off everywhere. No agent receives this skill.',
  );
});

test('slug rules: format, reserved mem- prefix, built-ins and taken names', () => {
  const taken = new Set(['pdf-tools']);
  const builtins = new Set(['agent-memory']);
  assert.equal(validateSkillSlug('new-skill', taken, builtins), '');
  assert.match(validateSkillSlug('', taken, builtins), /Choose a name/);
  assert.match(validateSkillSlug('Has Caps', taken, builtins), /lowercase/);
  assert.match(validateSkillSlug('a'.repeat(65), taken, builtins), /at most 64/);
  assert.match(validateSkillSlug('mem-abc', taken, builtins), /reserved/);
  assert.match(validateSkillSlug('agent-memory', taken, builtins), /built-in/);
  assert.match(validateSkillSlug('pdf-tools', taken, builtins), /already exists/);
  assert.equal(slugify('  My PDF Tools!  '), 'my-pdf-tools');
  assert.equal(slugify('x'.repeat(63) + ' y'), 'x'.repeat(63));
});

test('limits and extra file paths', () => {
  assert.deepEqual(skillLimitErrors('body', [{ path: 'a.md', content: 'x' }]), []);
  assert.equal(skillLimitErrors('x'.repeat(256 * 1024 + 1), []).length, 1);
  assert.match(skillLimitErrors('b', Array.from({ length: 17 }, (_, i) => ({ path: `f${i}`, content: '' })))[0], /at most 16/);
  assert.match(skillLimitErrors('b', [{ path: 'big', content: 'x'.repeat(1024 * 1024 + 1) }])[0], /1 MiB/);
  assert.equal(validateSkillFilePath('scripts/run.sh'), '');
  for (const bad of ['', '/etc/passwd', 'C:/x', 'a\\b', '../x', 'a//b', './a', 'SKILL.md']) {
    assert.notEqual(validateSkillFilePath(bad), '', bad);
  }
});

test('routes: list, new, edit and detail, with encoded slugs', () => {
  assert.deepEqual(parseSkillRoute('/skills'), { kind: 'list' });
  assert.deepEqual(parseSkillRoute('/skills/new'), { kind: 'new' });
  assert.deepEqual(parseSkillRoute('/skills/pdf-tools'), { kind: 'detail', slug: 'pdf-tools' });
  assert.deepEqual(parseSkillRoute('/skills/pdf-tools/edit'), { kind: 'edit', slug: 'pdf-tools' });
  assert.equal(parseSkillRoute('/memory'), null);
  assert.equal(skillDetailHref('pdf-tools'), '#/skills/pdf-tools');
  assert.equal(skillDetailHref('pdf-tools', 'installs'), '#/skills/pdf-tools?tab=installs');
  assert.equal(skillNewHref(true), '#/skills/new?import=1');
});
