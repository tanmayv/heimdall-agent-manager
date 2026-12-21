// Converting a memory skill into a catalog skill in the web UI
// (docs/plans/skills-catalog-and-usage.md §2.6; ticket T9): every row of the
// targeting table, the dialog's pre-fill for the automatic rows and the forced scope
// choice otherwise, the request body (keep_targeting only when the targeting is
// kept), slug rules, and the dialog under JSDOM posting the right body.
//
// The store is created BEFORE the JSDOM window (RTK captures requestAnimationFrame at
// store creation; see MEMORY "Avoid RTK batching callbacks on disposed JSDOM windows").
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_skills_convert_test.ts

import { REPO_ROOT, makeVaultStore } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import { Provider } from 'react-redux';

const convert = await import(`${REPO_ROOT}/src/ui/components/skills/skillConvert.ts`);
const { memorySkillSlug } = await import(`${REPO_ROOT}/src/ui/components/skills/skillModel.ts`);

const T = (t: Partial<Record<'agentIds' | 'projectIds' | 'templateIds' | 'bridgeIds', string[]>>) => ({
  agentIds: [], projectIds: [], templateIds: [], bridgeIds: [], ...t,
});

/* ------------------------------------------------------------------ *
 * §2.6 table
 * ------------------------------------------------------------------ */

test('row 1: no targeting converts to one global install', () => {
  const plan = convert.convertPlan(T({}));
  assert.deepEqual(plan, { automatic: true, scopes: [{ scope_kind: 'global', scope_id: '' }] });
});

test('row 2: exactly one of agents, projects, templates converts to one install per id', () => {
  assert.deepEqual(convert.convertPlan(T({ agentIds: ['agt_a', 'agt_b'] })), {
    automatic: true, scopes: [{ scope_kind: 'agent', scope_id: 'agt_a' }, { scope_kind: 'agent', scope_id: 'agt_b' }],
  });
  assert.deepEqual(convert.convertPlan(T({ projectIds: ['prj_1'] })), { automatic: true, scopes: [{ scope_kind: 'project', scope_id: 'prj_1' }] });
  assert.deepEqual(convert.convertPlan(T({ templateIds: ['tmpl_worker'] })), { automatic: true, scopes: [{ scope_kind: 'template', scope_id: 'tmpl_worker' }] });
});

test('row 3: an AND across two or more dimensions is not automatic', () => {
  for (const t of [
    T({ agentIds: ['a'], projectIds: ['p'] }),
    T({ projectIds: ['p'], templateIds: ['t'] }),
    T({ agentIds: ['a'], templateIds: ['t'] }),
    T({ agentIds: ['a'], projectIds: ['p'], templateIds: ['t'] }),
  ]) {
    const plan = convert.convertPlan(t);
    assert.equal(plan.automatic, false);
    assert.equal(plan.reason, 'and');
    assert.match(plan.message, /“A and B”/);
  }
});

test('row 4: any bridge limit is not automatic', () => {
  for (const t of [T({ bridgeIds: ['brg_1'] }), T({ bridgeIds: ['brg_1'], agentIds: ['a'] })]) {
    const plan = convert.convertPlan(t);
    assert.equal(plan.automatic, false);
    assert.equal(plan.reason, 'bridge');
    assert.match(plan.message, /not limited to a bridge/);
  }
});

/* ------------------------------------------------------------------ *
 * Pre-fill, forced choice and the request body
 * ------------------------------------------------------------------ */

test('automatic rows pre-fill the installs and send keep_targeting with the same list', () => {
  const state = convert.initialConvertState(convert.convertPlan(T({ templateIds: ['tmpl_worker', 'tmpl_reviewer'] })));
  assert.equal(state.mode, 'keep');
  assert.equal(state.canKeep, true);
  assert.equal(convert.convertValidation('release-checklist', state), '');
  assert.deepEqual(convert.convertRequestBody('release-checklist', state), {
    slug: 'release-checklist',
    keep_targeting: true,
    installs: [
      { slug: 'release-checklist', scope_kind: 'template', scope_id: 'tmpl_worker', enabled: true, pinned_revision: 0 },
      { slug: 'release-checklist', scope_kind: 'template', scope_id: 'tmpl_reviewer', enabled: true, pinned_revision: 0 },
    ],
  });
  // Switching to "choose" keeps the pre-filled list but no longer asks to keep targeting.
  const chosen = { ...state, mode: 'choose' as const };
  assert.equal(convert.convertRequestBody('release-checklist', chosen).keep_targeting, false);
});

test('non-automatic rows force an explicit scope choice before converting', () => {
  const state = convert.initialConvertState(convert.convertPlan(T({ projectIds: ['p'], templateIds: ['t'] })));
  assert.deepEqual(state, { mode: 'choose', scopes: [], canKeep: false });
  assert.equal(convert.convertValidation('release-checklist', state), 'Choose at least one place to install this skill.');
  // keep is impossible even if a caller tries it.
  assert.equal(convert.convertValidation('release-checklist', { ...state, mode: 'keep' }), 'Choose where to install this skill.');
  assert.equal(convert.convertRequestBody('x', { ...state, mode: 'keep' }).keep_targeting, false);

  let scopes = convert.addConvertScope(state.scopes, { scope_kind: 'project', scope_id: 'p' });
  scopes = convert.addConvertScope(scopes, { scope_kind: 'project', scope_id: 'p' });
  scopes = convert.addConvertScope(scopes, { scope_kind: 'agent', scope_id: '' });
  scopes = convert.addConvertScope(scopes, { scope_kind: 'global', scope_id: 'ignored' });
  assert.deepEqual(scopes, [{ scope_kind: 'project', scope_id: 'p' }, { scope_kind: 'global', scope_id: '' }], 'duplicates and empty targets are dropped');
  const next = { ...state, scopes };
  assert.equal(convert.convertValidation('release-checklist', next), '');
  const body = convert.convertRequestBody('release-checklist', next);
  assert.equal(body.keep_targeting, false);
  assert.deepEqual(body.installs.map((i: any) => [i.scope_kind, i.scope_id]), [['project', 'p'], ['global', '']]);
  assert.deepEqual(convert.removeConvertScope(scopes, { scope_kind: 'global', scope_id: '' }), [{ scope_kind: 'project', scope_id: 'p' }]);
});

test('slug suggestion and validation', () => {
  assert.equal(convert.suggestConvertSlug('Release Checklist!', 'mem_1'), 'release-checklist');
  assert.equal(convert.suggestConvertSlug('mem stuff', 'mem_1'), 'stuff', 'never suggests the reserved mem- prefix');
  assert.equal(convert.suggestConvertSlug('', 'mem_18aa'), 'skill-18aa');
  const ok = convert.initialConvertState(convert.convertPlan(T({})));
  assert.match(convert.convertValidation('mem-x', ok), /reserved/);
  assert.match(convert.convertValidation('Bad Name', ok), /lowercase/);
  assert.match(convert.convertValidation('taken', ok, new Set(['taken'])), /already exists/);
  assert.match(convert.convertValidation('agent-memory', ok, new Set(), new Set(['agent-memory'])), /built-in/);
});

test('memory slugs mirror the Hub rule (domain.skill_memory_slug)', () => {
  assert.equal(memorySkillSlug('mem_18eb56a59032c06b'), 'mem-18eb56a59032c06b');
  assert.equal(memorySkillSlug('  MEM__a.b/c:d '), 'mem-a-b-c-d');
  assert.equal(memorySkillSlug('mem_x!y'), 'mem-xy');
});

test('targeting summary in words', () => {
  assert.equal(convert.targetingSummary(T({})), 'All agents.');
  const names = (kind: string, id: string) => (kind === 'project' && id === 'p' ? 'heimdall' : '');
  assert.equal(convert.targetingSummary(T({ projectIds: ['p'], templateIds: ['t'] }), names), 'Agents matching projects heimdall, and role templates t.');
});

/* ------------------------------------------------------------------ *
 * The dialog under JSDOM
 * ------------------------------------------------------------------ */

type Posted = { path: string; body: any };

function installConvertFetch(memory: Record<string, unknown>): Posted[] {
  const posted: Posted[] = [];
  (globalThis as any).fetch = async (input: any, init: any = {}) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    const method = String(init?.method || 'GET').toUpperCase();
    let body: unknown = { data: [] };
    if (method === 'GET' && url.pathname.endsWith(`/memories/${memory.memory_id}`)) body = { data: memory };
    if (method === 'POST' && url.pathname.endsWith('/convert')) {
      const sent = JSON.parse(String(init.body || '{}'));
      posted.push({ path: url.pathname, body: sent });
      body = { data: { slug: sent.slug, skill_id: 'skl_new', source: 'memory', source_ref: memory.memory_id, status: 'active', installs: [] } };
    }
    const text = JSON.stringify(body);
    return {
      ok: true, status: method === 'POST' ? 201 : 200,
      headers: { get: (h: string) => (h.toLowerCase() === 'content-type' ? 'application/json' : null) },
      text: async () => text, json: async () => JSON.parse(text),
    } as any;
  };
  return posted;
}

async function withDom<T>(fn: () => Promise<T>): Promise<T> {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!doctype html><div id="root"></div>', { url: 'http://localhost/#/skills/mem-a', pretendToBeVisual: true });
  const g = globalThis as any;
  const names = ['window', 'document', 'HTMLElement', 'HTMLInputElement', 'HTMLTextAreaElement', 'Node', 'navigator', 'getComputedStyle', 'requestAnimationFrame', 'cancelAnimationFrame', 'IS_REACT_ACT_ENVIRONMENT', 'CSS', 'matchMedia', 'ResizeObserver', 'localStorage'];
  const previous = new Map(names.map((name) => [name, Object.getOwnPropertyDescriptor(g, name)]));
  const values: Record<string, unknown> = {
    IS_REACT_ACT_ENVIRONMENT: true,
    CSS: { escape: (v: string) => v.replace(/[^a-zA-Z0-9_-]/g, (c) => `\\${c}`) },
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} }),
    ResizeObserver: class { observe() {} unobserve() {} disconnect() {} },
  };
  for (const name of names) {
    Object.defineProperty(g, name, { configurable: true, writable: true, value: name in values ? values[name] : dom.window[name] });
  }
  dom.window.matchMedia = values.matchMedia;
  dom.window.ResizeObserver = values.ResizeObserver;
  dom.window.HTMLElement.prototype.scrollIntoView = () => {};
  try {
    return await fn();
  } finally {
    dom.window.close();
    for (const [name, descriptor] of previous) {
      if (descriptor) Object.defineProperty(g, name, descriptor);
      else delete g[name];
    }
  }
}

const EMPTY_DIM = { options: [], byId: new Map(), loading: false, failed: false, retry: () => {} };
const CATALOG = { agentIds: EMPTY_DIM, projectIds: EMPTY_DIM, templateIds: EMPTY_DIM, bridgeIds: EMPTY_DIM };

async function renderDialog(store: any, onConverted: (detail: any) => void) {
  const { SkillConvertDialog } = await import(`${REPO_ROOT}/src/ui/components/skills/SkillConvertDialog.tsx`);
  const { createRoot } = await import('react-dom/client');
  const root = createRoot((globalThis as any).document.getElementById('root'));
  const skill = { slug: 'mem-a', skill_id: '', source: 'memory', source_ref: 'mem_a', status: 'active', title: 'Release checklist', installs: [], deliveries: [] };
  await React.act(async () => root.render(React.createElement(Provider, {
    store,
    children: React.createElement(SkillConvertDialog, {
      open: true, skill, catalog: CATALOG, nameOf: () => '', takenSlugs: new Set(['taken']), builtinSlugs: new Set(),
      onClose: () => {}, onConverted,
    }),
  })));
  return root;
}

async function unmount(root: any, store: any) {
  const { heimdallApi } = await import(`${REPO_ROOT}/src/ui/api/heimdallApi.ts`);
  await React.act(async () => root.unmount());
  store.dispatch(heimdallApi.util.resetApiState());
}

async function settle(ready: () => boolean, label: string) {
  for (let i = 0; i < 100; i += 1) {
    if (ready()) return;
    await React.act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
  }
  assert.fail(`timed out waiting for ${label}`);
}

const byId = (id: string) => (globalThis as any).document.querySelector(`[data-debug-id="${id}"]`);

/** Click an element, or the input inside it (Radio/Checkbox put the id on either). */
async function click(id: string) {
  const el = byId(id);
  assert.ok(el, `missing ${id}`);
  const target = el.tagName === 'INPUT' || el.tagName === 'BUTTON' ? el : (el.querySelector('input,button') || el);
  await React.act(async () => { target.click(); });
}

test('dialog: an automatic memory is pre-filled and converts with keep_targeting', async () => {
  const store = await makeVaultStore();
  await withDom(async () => {
    const posted = installConvertFetch({ memory_id: 'mem_a', type: 'skill', status: 'active', title: 'Release checklist', template_ids: ['tmpl_worker'] });
    let converted: any = null;
    const root = await renderDialog(store, (detail) => { converted = detail; });
    await settle(() => Boolean(byId('skill-convert-mode-keep')) && byId('skill-convert-targeting')?.textContent.includes('tmpl_worker'), 'pre-filled dialog');
    assert.equal(byId('skill-convert-not-automatic-and'), null);
    assert.equal(byId('skill-convert-slug').value, 'release-checklist', 'the name is suggested from the title');
    await click('skill-convert-confirm');
    await settle(() => posted.length === 1 && converted !== null, 'convert request');
    assert.equal(posted[0].path, '/api/v1/skills/mem-a/convert');
    assert.equal(posted[0].body.keep_targeting, true);
    assert.deepEqual(posted[0].body.installs.map((i: any) => [i.scope_kind, i.scope_id]), [['template', 'tmpl_worker']]);
    assert.equal(converted.slug, 'release-checklist');
    await unmount(root, store);
  });
});

test('dialog: an AND-targeted memory forces a scope choice before anything is sent', async () => {
  const store = await makeVaultStore();
  await withDom(async () => {
    const posted = installConvertFetch({ memory_id: 'mem_a', type: 'skill', status: 'active', project_ids: ['prj_1'], template_ids: ['tmpl_worker'] });
    const root = await renderDialog(store, () => {});
    await settle(() => Boolean(byId('skill-convert-not-automatic-and')), 'forced-choice dialog');
    assert.equal(byId('skill-convert-mode-keep'), null, 'no option to keep an inexpressible targeting');
    assert.ok(byId('skill-convert-scopes-empty'));
    await click('skill-convert-confirm');
    await settle(() => Boolean(byId('skill-convert-validation')), 'validation message');
    assert.match(byId('skill-convert-validation').textContent, /Choose at least one place/);
    assert.equal(posted.length, 0, 'nothing is sent without a scope');

    // "All agents" is the default pick; add it, then convert.
    await click('skill-convert-scope-add');
    await settle(() => Boolean(byId('skill-convert-scope-remove-global-all')), 'scope added');
    await click('skill-convert-confirm');
    await settle(() => posted.length === 1, 'convert request');
    assert.equal(posted[0].body.keep_targeting, false);
    assert.deepEqual(posted[0].body.installs.map((i: any) => [i.scope_kind, i.scope_id]), [['global', '']]);
    await unmount(root, store);
  });
});

test('dialog: a bridge-limited memory explains the bridge limit', async () => {
  const store = await makeVaultStore();
  await withDom(async () => {
    installConvertFetch({ memory_id: 'mem_a', type: 'skill', status: 'active', bridge_ids: ['brg_1'] });
    const root = await renderDialog(store, () => {});
    await settle(() => Boolean(byId('skill-convert-not-automatic-bridge')), 'bridge-limited dialog');
    assert.match(byId('skill-convert-not-automatic-bridge').textContent, /not limited to a bridge/);
    await unmount(root, store);
  });
});
