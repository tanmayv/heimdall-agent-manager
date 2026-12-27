// Settings › Provider groups (REQ-PG-6, T7): the list, the empty state, and the
// drill-in editor (Name, Pick, ordered Models with inline "Paused: quota · Retry now",
// Add model, Delete group), all on #/settings/provider-groups.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_provider_groups_settings_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';
import { JSDOM } from 'jsdom';
import { Provider } from 'react-redux';
import { createRoot } from 'react-dom/client';
import { makeVaultStore, unlockVault, lockVaultFully } from './helpers/vaultEndpointHarness.ts';

const { SettingsModal, SETTINGS_CATEGORIES } = await import('../src/ui/components/settings/SettingsModal.tsx');
const { resolveSettingsTab, normalizeSettingsTab } = await import('../src/ui/utils/settingsRouting.ts');
const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');

test('Provider groups is its own Settings category, right below Bridges', () => {
  const ids = SETTINGS_CATEGORIES.map((c) => c.id);
  assert.equal(ids.indexOf('provider-groups'), ids.indexOf('bridges') + 1);
  assert.equal(SETTINGS_CATEGORIES.find((c) => c.id === 'provider-groups')?.label, 'Provider groups');
  assert.equal(resolveSettingsTab('#/settings/provider-groups?group=pg_1'), 'provider-groups');
  assert.equal(normalizeSettingsTab('provider-groups'), 'provider-groups');
  assert.equal(normalizeSettingsTab('providers'), 'bridges', 'old Providers links still open Bridges');
});

test('list, editor with inline cooldown + Retry now, reorder, and the empty state', async () => {
  const dom = new JSDOM('<!doctype html><div id="root"></div>', {
    url: 'http://localhost/#/settings/provider-groups', pretendToBeVisual: true,
  });
  const win = dom.window as any;
  win.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} });
  const replacements = {
    window: win, document: win.document, HTMLElement: win.HTMLElement,
    Element: win.Element, Node: win.Node, MutationObserver: win.MutationObserver, KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win), IS_REACT_ACT_ENVIRONMENT: true,
    requestAnimationFrame: (callback: any) => setTimeout(callback, 0), cancelAnimationFrame: clearTimeout,
  };
  const old = Object.fromEntries(Object.keys(replacements).map((key) => [key, (globalThis as any)[key]]));
  Object.assign(globalThis, replacements);
  const store = await makeVaultStore();
  await unlockVault(store, '11'.repeat(32));
  const previousFetch = globalThis.fetch;
  const calls: string[] = [];
  const entry = (position: number, provider: string, model = '') => ({ position, provider, provider_profile: '', model, transport: '' });
  let groups: any[] = [
    { provider_group_id: 'pg_fast', name: 'Fast coding', description: '', strategy: 'ordered', revision: 2,
      entries: [entry(0, 'claude', 'sonnet'), entry(1, 'codex', 'gpt-5'), entry(2, 'grok', 'grok-4')], created_at: '', updated_at: '' },
    { provider_group_id: 'pg_cheap', name: 'Cheap reviews', description: '', strategy: 'round_robin', revision: 1,
      entries: [entry(0, 'antigravity'), entry(1, 'grok')], created_at: '', updated_at: '' },
  ];
  const bridges = [{ bridge_id: 'bridge_a', label: 'tower-01', status: 'online' }];
  const providerRows = [
    { provider: 'claude', profile_id: 'claude', display_name: 'Claude Code', catalog_state: 'active', models: [{ model_id: 'sonnet' }, { model_id: 'opus' }] },
    { provider: 'codex', profile_id: 'codex', display_name: 'Codex', catalog_state: 'active', models: [{ model_id: 'gpt-5' }] },
    { provider: 'grok', profile_id: 'grok', display_name: 'Grok', catalog_state: 'active', models: [{ model_id: 'grok-4' }] },
  ];
  const puts: any[] = [];
  const clears: any[] = [];
  let skipCause = 'quota_exhausted';
  let clearedCount = 1;
  globalThis.fetch = async (url: any, init: any = {}) => {
    const method = init.method || 'GET';
    const path = String(url);
    calls.push(method + ' ' + path);
    let body: any;
    if (path.endsWith('/provider-groups') && method === 'GET') body = { provider_groups: groups };
    else if (path.includes('/resolve-preview')) {
      body = { provider_group_id: 'pg_fast', bridge_id: 'bridge_a', strategy: 'ordered',
        selected: { position: 0, provider: 'claude', provider_profile: '', model: 'sonnet', entry_model: 'sonnet', transport: 'acp', transport_source: 'catalog', acp_fallback: false },
        skipped: [{ position: 1, reason: 'cooling_down', cause: skipCause }] };
    } else if (path.endsWith('/provider-groups/cooldowns/clear')) {
      clears.push(JSON.parse(init.body));
      body = { bridge_id: 'bridge_a', cleared: clearedCount };
    }
    else if (path.includes('/provider-groups/pg_fast') && method === 'PUT') {
      const sent = JSON.parse(init.body);
      puts.push(sent);
      groups = groups.map((g) => g.provider_group_id === 'pg_fast' ? { ...g, ...sent, revision: g.revision + 1 } : g);
      body = groups[0];
    } else if (path.endsWith('/bridges')) body = { bridges };
    else body = { providers: providerRows };
    return new Response(JSON.stringify({ data: body }), { headers: { 'content-type': 'application/json' } });
  };
  const root = createRoot(win.document.getElementById('root')!);
  const q = (id: string) => win.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  const tick = () => new Promise((resolve) => setTimeout(resolve, 35));
  const settle = async () => { await act(tick); await act(tick); };
  const navigate = async (hash: string) => {
    await act(async () => { win.location.hash = hash; await tick(); });
    await settle();
  };
  try {
    await act(async () => {
      root.render(React.createElement(Provider, { store }, React.createElement(SettingsModal, { open: true, initialTab: 'provider-groups', onOpenChange: () => {}, user: { name: 'Test' } })));
      await tick();
    });
    await settle();

    // 1. The list: name, "<pick> · N models", provider badges, the help caption and New group.
    assert.equal(q('settings-desktop-content')!.querySelector('h1')?.textContent?.trim(), 'Provider groups');
    assert.ok(q('provider-groups-new'), 'New group sits in the header');
    assert.match(q('provider-group-row-pg_fast')!.textContent!, /Fast codingIn order · 3 models/);
    assert.match(q('provider-group-row-pg_cheap')!.textContent!, /Cheap reviewsTake turns · 2 models/);
    assert.ok(q('provider-group-row-pg_fast-providers'));
    assert.equal(q('provider-groups-help')!.textContent, "Pick a group anywhere you pick a model. Agents use the first one that's available.");

    // 2. Drill in: Name, Pick, Models in order, and the cooldown inline on its row.
    await act(async () => { q('provider-group-row-pg_fast')!.click(); await tick(); });
    await settle();
    assert.equal(win.location.hash, '#/settings/provider-groups?group=pg_fast');
    assert.ok(q('provider-group-editor'));
    assert.equal(q('settings-desktop-content')!.querySelector('h1')?.textContent?.trim(), 'Fast coding', 'the header names the group; the back button says "Provider groups"');
    assert.equal(win.document.activeElement, q('settings-desktop-content')!.querySelector('h1'), 'drilling in moves focus to the new title');
    assert.equal(q('provider-groups-new'), null, 'New group leaves the header while editing');
    assert.equal((q('provider-group-editor-name') as HTMLInputElement).value, 'Fast coding');
    const radios = Array.from(q('provider-group-editor-strategy')!.querySelectorAll('input[type="radio"]')) as HTMLInputElement[];
    assert.deepEqual(radios.map((r) => r.closest('label')?.textContent), ['In order', 'Take turns', 'Least recent', 'Most recent']);
    assert.equal(radios[0].checked, true);
    assert.match(q('provider-group-editor-entry-0')!.textContent!, /Claude Code/);
    assert.match(q('provider-group-editor-entry-1-paused')!.textContent!, /Paused: quota·Retry now/);
    assert.equal(q('provider-group-editor-entry-0-paused'), null);
    assert.equal(q('provider-group-editor-save-bar'), null, 'nothing changed: no save bar');
    assert.ok(calls.some((c) => c.startsWith('POST') && c.includes('/provider-groups/pg_fast/resolve-preview?bridge_id=bridge_a')));

    // Retry now clears that model's cooldown on the bridge. Quota and sign-in pauses are
    // profile-wide on the Hub, so the body names the provider profile and never the model
    // (a body with `model` clears only the per-model cooldown and would leave the pause).
    await act(async () => { q('provider-group-editor-entry-1-retry')!.click(); await tick(); });
    await settle();
    assert.deepEqual(clears, [{ bridge_id: 'bridge_a', provider: 'codex' }]);
    assert.equal(q('provider-group-editor-clear-note'), null, 'something was cleared: no note');

    skipCause = 'auth_required';
    clearedCount = 0;
    await act(async () => { store.dispatch(heimdallApi.util.invalidateTags(['ProviderGroupPreview'])); await tick(); });
    await settle();
    assert.match(q('provider-group-editor-entry-1-paused')!.textContent!, /Paused: auth/);
    await act(async () => { q('provider-group-editor-entry-1-retry')!.click(); await tick(); });
    await settle();
    assert.deepEqual(clears[1], { bridge_id: 'bridge_a', provider: 'codex' });
    assert.match(q('provider-group-editor-clear-note')!.textContent!, /Nothing was paused/);

    // Reorder with the handle's arrow keys, switch the Pick, then save the whole group.
    await act(async () => {
      q('provider-group-editor-entry-1-handle')!.dispatchEvent(new win.KeyboardEvent('keydown', { key: 'ArrowUp', bubbles: true }));
      await tick();
    });
    await act(async () => { radios[1].click(); await tick(); });
    assert.match(q('provider-group-editor-entry-0')!.textContent!, /Codex/);
    assert.ok(q('provider-group-editor-save-bar'));
    await act(async () => { q('provider-group-editor-save')!.click(); await tick(); });
    await settle();
    assert.equal(puts.length, 1);
    assert.equal(puts[0].strategy, 'round_robin');
    assert.equal(puts[0].expected_revision, 2);
    assert.deepEqual(puts[0].entries.map((e: any) => [e.position, e.provider, e.model]), [[0, 'codex', 'gpt-5'], [1, 'claude', 'sonnet'], [2, 'grok', 'grok-4']]);

    // Add model appends a row that asks for its provider first; Delete group asks to confirm.
    await act(async () => { q('provider-group-editor-add-entry')!.click(); await tick(); });
    assert.ok(q('provider-group-editor-entry-3-provider'));
    await act(async () => { q('provider-group-editor-delete')!.click(); await tick(); });
    assert.match(q('provider-group-editor-delete-confirm')!.textContent!, /Delete Fast coding\?/);

    // Back link returns to the list.
    await act(async () => { q('provider-group-editor-back')!.click(); await tick(); });
    await settle();
    assert.ok(q('provider-groups-list'));
    assert.equal(q('settings-desktop-content')!.querySelector('h1')?.textContent?.trim(), 'Provider groups');

    // 3. No groups: the clean empty state with its own New group.
    groups = [];
    await act(async () => { store.dispatch(heimdallApi.util.invalidateTags([{ type: 'ProviderGroups', id: 'LIST' }])); await tick(); });
    await settle();
    assert.ok(q('provider-groups-empty'));
    assert.ok(q('provider-groups-empty-new'));
    await act(async () => { q('provider-groups-empty-new')!.click(); await tick(); });
    await settle();
    assert.equal(win.location.hash, '#/settings/provider-groups?group=new');
    assert.equal(q('provider-group-editor-delete'), null, 'a new group has nothing to delete');
    assert.ok(q('provider-group-editor-save-bar'), 'a new group shows Create');
    await navigate('#/settings/provider-groups?group=pg_gone');
    assert.ok(q('provider-group-missing'));
  } finally {
    await act(async () => { root.unmount(); store.dispatch(heimdallApi.util.resetApiState()); });
    await lockVaultFully(store);
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 600)); });
    globalThis.fetch = previousFetch;
    Object.assign(globalThis, old);
    dom.window.close();
  }
});
