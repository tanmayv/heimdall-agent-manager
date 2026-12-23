// Skills pages under JSDOM (docs/plans/skills-catalog-and-usage.md §6.2-§6.3, ticket T8):
// the list renders decrypted cards (masked while locked), built-in skills offer no
// edit or install controls, a catalog skill's detail offers them, and every
// data-debug-id in the Skills components is registered in docs/ui-debug-ids.md.
//
// The store is created BEFORE the JSDOM window (RTK captures requestAnimationFrame at
// store creation; see MEMORY "Avoid RTK batching callbacks on disposed JSDOM windows").
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_skills_page_test.ts

import { REPO_ROOT, lockVaultFully, makeVaultStore, unlockVault } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import React from 'react';
import { Provider } from 'react-redux';

const KEY_HEX = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const { encryptVaultText } = await import(`${REPO_ROOT}/src/ui/utils/vaultCrypto.ts`);
const { keyringFromHex } = await import(`${REPO_ROOT}/tests/helpers/vaultTestKeyring.ts`);

type Routes = Record<string, unknown>;

/** A fetch stub that answers by path (query ignored); unknown paths get an empty list. */
function installRoutedFetch(routes: Routes): string[] {
  const seen: string[] = [];
  (globalThis as any).fetch = async (input: any, init: any = {}) => {
    const url = String(input?.url ?? input);
    const method = String(init?.method || 'GET').toUpperCase();
    seen.push(`${method} ${url}`);
    const pathOnly = url.replace(/^https?:\/\/[^/]+/, '').split('?')[0];
    const body = routes[`${method} ${pathOnly}`] ?? routes[pathOnly] ?? { data: [] };
    const text = JSON.stringify(body);
    return {
      ok: true,
      status: 200,
      headers: { get: (h: string) => (h.toLowerCase() === 'content-type' ? 'application/json' : null) },
      text: async () => text,
      json: async () => JSON.parse(text),
    } as any;
  };
  return seen;
}

async function withDom<T>(hash: string, fn: (dom: any) => Promise<T>): Promise<T> {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!doctype html><div id="root"></div>', { url: `http://localhost/${hash}`, pretendToBeVisual: true });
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
    return await fn(dom);
  } finally {
    dom.window.close();
    for (const [name, descriptor] of previous) {
      if (descriptor) Object.defineProperty(g, name, descriptor);
      else delete g[name];
    }
  }
}

async function render(store: any, element: React.ReactElement) {
  const { createRoot } = await import('react-dom/client');
  const root = createRoot((globalThis as any).document.getElementById('root'));
  await React.act(async () => root.render(React.createElement(Provider, { store, children: element })));
  return root;
}

/**
 * Unmount, then reset the API state: RTK schedules a cache-removal timer per
 * unsubscribed query (30 s, and 600 s for the scope catalogs), which would keep the
 * test process alive long after the assertions finish. resetApiState clears them.
 */
async function unmount(root: any, store: any) {
  const { heimdallApi } = await import(`${REPO_ROOT}/src/ui/api/heimdallApi.ts`);
  await React.act(async () => root.unmount());
  store.dispatch(heimdallApi.util.resetApiState());
}

/** Let queries, decryption effects and lazy state settle until `ready` holds. */
async function settle(ready: () => boolean, label: string) {
  for (let i = 0; i < 100; i += 1) {
    if (ready()) return;
    await React.act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
  }
  assert.fail(`timed out waiting for ${label}`);
}

const byId = (id: string) => (globalThis as any).document.querySelector(`[data-debug-id="${id}"]`);

async function sealedRows(key: any) {
  return {
    data: [
      { slug: 'agent-memory', source: 'builtin', status: 'active' },
      { slug: 'mem-18aa', source: 'memory', source_ref: 'mem_18aa', status: 'active', title: await encryptVaultText('Memory skill', key) },
      { slug: 'pdf-tools', skill_id: 'skl_1', source: 'user', status: 'active', revision: 2, installs_total: 2, installs_enabled: 1,
        title: await encryptVaultText('PDF tools', key), description: await encryptVaultText('Use for PDFs', key) },
    ],
    page: { has_more: false, next_cursor: '' },
  };
}

const INSTALLS = {
  data: [
    { install_id: 'ski_1', skill_id: 'skl_1', slug: 'pdf-tools', scope_kind: 'global', scope_id: '', enabled: true, pinned_revision: 0 },
    { install_id: 'ski_2', skill_id: 'skl_1', slug: 'pdf-tools', scope_kind: 'template', scope_id: 'tpl_reviewer', enabled: false, pinned_revision: 0 },
  ],
};

test('list: decrypted cards, install summary and source badges, with debug ids', async () => {
  const store = await makeVaultStore();
  const key = await unlockVault(store, KEY_HEX);
  const rows = await sealedRows(key);
  await withDom('#/skills', async () => {
    installRoutedFetch({ '/api/v1/skills': rows, '/api/v1/skill-installs': INSTALLS });
    const SkillListPage = (await import(`${REPO_ROOT}/src/ui/components/skills/SkillListPage.tsx`)).default;
    const root = await render(store, React.createElement(SkillListPage));
    await settle(() => Boolean(byId('skill-row-pdf-tools')) && (globalThis as any).document.body.textContent.includes('PDF tools'), 'decrypted list');
    const text = (globalThis as any).document.body.textContent as string;
    for (const id of ['skill-list-page', 'skill-tab-all', 'skill-tab-installed', 'skill-tab-builtin', 'skill-tab-memory', 'skill-tab-archived', 'skill-add', 'skill-import-btn', 'skill-rows', 'skill-row-agent-memory', 'skill-row-mem-18aa']) {
      assert.ok(byId(id), `missing data-debug-id ${id}`);
    }
    assert.ok(text.includes('Use for PDFs'));
    assert.equal(byId('skill-row-reach-pdf-tools').textContent, 'All agents, except agents using the tpl_reviewer template');
    assert.match(byId('skill-row-reach-agent-memory').textContent, /Every agent receives it/);
    assert.equal(byId('skill-row-source-agent-memory').textContent, 'Built-in');
    assert.ok(!(globalThis as any).document.body.innerHTML.includes('vault:v2:'), 'no ciphertext in the DOM');
    await unmount(root, store);
  });
  await lockVaultFully(store);
});

test('list while locked: slugs show, sealed text is masked, no ciphertext reaches the DOM', async () => {
  const store = await makeVaultStore();
  const rows = await sealedRows(await keyringFromHex(KEY_HEX));
  await lockVaultFully(store);
  await withDom('#/skills', async () => {
    installRoutedFetch({ '/api/v1/skills': rows, '/api/v1/skill-installs': INSTALLS });
    const SkillListPage = (await import(`${REPO_ROOT}/src/ui/components/skills/SkillListPage.tsx`)).default;
    const root = await render(store, React.createElement(SkillListPage));
    await settle(() => Boolean(byId('skill-row-pdf-tools')), 'locked list');
    const html = (globalThis as any).document.body.innerHTML as string;
    assert.ok(byId('skill-row-slug-pdf-tools').textContent === 'pdf-tools');
    assert.ok(!html.includes('vault:v2:'), 'no ciphertext in the DOM');
    assert.ok(html.includes('Encrypted'), 'the masked placeholder is shown');
    assert.ok(!html.includes('PDF tools'));
    await unmount(root, store);
  });
});

test('detail: a built-in skill shows its SKILL.md and no edit, install or archive controls', async () => {
  const store = await makeVaultStore();
  await withDom('#/skills/agent-memory', async () => {
    installRoutedFetch({ '/api/v1/skills/agent-memory': { data: { slug: 'agent-memory', source: 'builtin', status: 'active', content: '# Agent memory\n\nUse ham-ctl memory.', installs: [] } } });
    const SkillDetailPage = (await import(`${REPO_ROOT}/src/ui/components/skills/SkillDetailPage.tsx`)).default;
    const root = await render(store, React.createElement(SkillDetailPage, { slug: 'agent-memory' }));
    await settle(() => Boolean(byId('skill-builtin-note')), 'built-in detail');
    assert.ok((globalThis as any).document.body.textContent.includes('Use ham-ctl memory.'));
    for (const id of ['skill-view-edit', 'skill-view-install', 'skill-view-archive', 'skill-detail-tab-installs']) {
      assert.equal(byId(id), null, `${id} must not render for a built-in skill`);
    }
    await unmount(root, store);
  });
});

test('detail: a memory skill links to its memory and offers no catalog controls', async () => {
  const store = await makeVaultStore();
  await withDom('#/skills/mem-18aa', async () => {
    installRoutedFetch({ '/api/v1/skills/mem-18aa': { data: { slug: 'mem-18aa', source: 'memory', source_ref: 'mem_18aa', status: 'active', body: 'memory body', installs: [] } } });
    const SkillDetailPage = (await import(`${REPO_ROOT}/src/ui/components/skills/SkillDetailPage.tsx`)).default;
    const root = await render(store, React.createElement(SkillDetailPage, { slug: 'mem-18aa' }));
    await settle(() => Boolean(byId('skill-memory-note')), 'memory detail');
    assert.ok(byId('skill-memory-open'));
    for (const id of ['skill-view-edit', 'skill-view-install', 'skill-view-archive']) assert.equal(byId(id), null, id);
    await unmount(root, store);
  });
});

test('detail: a catalog skill decrypts, offers Edit, Install and Archive, and summarises installs', async () => {
  const store = await makeVaultStore();
  const key = await unlockVault(store, KEY_HEX);
  const detail = {
    data: {
      slug: 'pdf-tools', skill_id: 'skl_1', source: 'user', status: 'active', revision: 2, current_revision: 2,
      title: await encryptVaultText('PDF tools', key),
      description: await encryptVaultText('Use for PDFs', key),
      body: await encryptVaultText('# Extract\n\nRun the script.', key),
      files: await encryptVaultText(JSON.stringify([{ path: 'scripts/extract.sh', content: 'echo hi' }]), key),
      installs: INSTALLS.data,
    },
  };
  await withDom('#/skills/pdf-tools?tab=installs', async () => {
    installRoutedFetch({ '/api/v1/skills/pdf-tools': detail, '/api/v1/skills/pdf-tools/revisions': { data: [] } });
    const SkillDetailPage = (await import(`${REPO_ROOT}/src/ui/components/skills/SkillDetailPage.tsx`)).default;
    const root = await render(store, React.createElement(SkillDetailPage, { slug: 'pdf-tools' }));
    await settle(() => Boolean(byId('skill-install-summary')) && (globalThis as any).document.body.textContent.includes('PDF tools'), 'catalog detail');
    for (const id of ['skill-view-edit', 'skill-view-install', 'skill-view-archive', 'skill-detail-tab-overview', 'skill-detail-tab-installs', 'skill-detail-tab-revisions', 'skill-installs-add', 'skill-install-row-ski_1', 'skill-install-enabled-ski_1', 'skill-install-pin-ski_1', 'skill-install-remove-ski_1']) {
      assert.ok(byId(id), `missing data-debug-id ${id}`);
    }
    assert.equal(byId('skill-install-summary').textContent, 'All agents, except agents using the tpl_reviewer template');
    assert.ok(byId('skill-detail-tab-usage'), 'catalog skills have a Usage tab (T9)');
    assert.ok(byId('skill-deliveries-empty'), 'the Installs tab lists per-bridge delivery (T9)');
    assert.ok(!(globalThis as any).document.body.innerHTML.includes('vault:v2:'));
    await unmount(root, store);
  });
  await lockVaultFully(store);
});

test('every data-debug-id in the Skills components is registered in docs/ui-debug-ids.md', () => {
  const registry = fs.readFileSync(path.join(REPO_ROOT, 'docs/ui-debug-ids.md'), 'utf8');
  const dir = path.join(REPO_ROOT, 'src/ui/components/skills');
  const ids = new Set<string>();
  for (const file of fs.readdirSync(dir).filter((f) => f.endsWith('.tsx'))) {
    const source = fs.readFileSync(path.join(dir, file), 'utf8');
    for (const match of source.matchAll(/(?:data-debug-id|debugId)=(?:"([^"]+)"|\{`([^`]+)`\})/g)) ids.add(match[1] || match[2]);
  }
  assert.ok(ids.size > 40, `expected the Skills components to carry many debug ids, found ${ids.size}`);
  const missing = [...ids].filter((id) => !registry.includes(`\`${id}\``));
  assert.deepEqual(missing, [], 'register these ids in docs/ui-debug-ids.md');
});
