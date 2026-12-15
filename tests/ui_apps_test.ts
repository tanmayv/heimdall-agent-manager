// Apps & Scripts pages: gating, what leaves the device, what stays in the store, live updates, links.
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_apps_test.ts
import { REPO_ROOT } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import React from 'react';

const A = '../src/ui/components/apps/';
const model = await import(`${A}appsModel.ts`);
const { resolveAppsAccess, filterAppsNavEntries } = await import(`${A}appsExperiment.ts`);
const { APPS_EXPERIMENT_KEY, EXPERIMENTAL_FLAGS } = await import('../src/ui/components/settings/experimentFlags.ts');
const { takeAppLink, onAppLinkReveal } = await import('../src/ui/services/appLinkReveal.ts');
const client = await import(`${A}appsClient.ts`);
const { setActiveVaultKey, decryptVaultCommand } = await import('../src/ui/utils/vaultCrypto.ts');
const { keyringFromHex } = await import('./helpers/vaultTestKeyring.ts');

const BOOT = '00112233445566778899aabbccddeeff';
const TOKEN_URL = 'https://abcd2345-app.example.com/__ninjy/link#applink_secret';
const COMMIT = '0123456789abcdef0123456789abcdef01234567';

const run = (over: object = {}) => ({
  run_id: 'apprun_1', app_id: 'app_1', env_id: 'appenv_p', version_id: 'appver_1', script: '', source: 'published', commit: COMMIT, status: 'running',
  desired: 'running', reason: '', reason_detail: '', bridge_id: 'brg', dirty: false, inputs: {}, exit_code: null, started_by: { kind: 'user', id: 'u' },
  created_at: '2026-12-01T10:00:00Z', started_at: '2026-12-01T10:00:00Z', finished_at: '', processes: null, ...over,
});
const app = (prod: object = {}) => ({
  app_id: 'app_1', project_id: 'prj', slug: 'photos', name: 'Photos', description: '', state: 'active', manifest_path: '.ninjy/apps/photos.json',
  release: { kind: 'branch', ref: 'main' }, newest_version: null, checked_at: '', check_error: '', created_at: '', updated_at: '',
  envs: [
    { env_id: 'appenv_p', name: 'prod', url_label: 'abcd2345', url: 'https://abcd2345-app.example.com/', desired: 'stopped', status: 'stopped', update_available: false, run: null, bindings: null, granted_on: ['brg'], ...prod },
    { env_id: 'appenv_d', name: 'dev', url_label: 'efgh2345', url: '', desired: 'stopped', status: 'stopped', update_available: false, run: null, bindings: null, granted_on: null },
  ],
}) as any;
const PKG = {
  known: true, commit: COMMIT,
  processes: [{ name: 'web', role: 'web', port: 'http', health: '/', restart: 'on-failure', needs: null, secrets: ['API_KEY'], volumes: null, expose: true }],
  scripts: [{ name: 'load', role: 'web', needs: null, secrets: null, volumes: null, timeout_seconds: 0, stops_app: false, inputs: [
    { name: 'title', type: 'text', label: 'Title', required: true }, { name: 'token', type: 'secret', label: 'Token', required: true },
  ] }],
};

interface Call { method: string; path: string; body: any }
/** Serves `routes` ("METHOD /path" to data, a function or an Error) and records every call. */
function serve(routes: Record<string, any>): Call[] {
  const calls: Call[] = [];
  (globalThis as any).fetch = async (input: any, init: any = {}) => {
    const url = String(input).replace(/^.*\/api\/v1/, '');
    const method = init.method ?? 'GET';
    calls.push({ method, path: url, body: init.body ? JSON.parse(init.body) : undefined });
    const found = routes[`${method} ${url}`] ?? routes[`${method} ${url.split('?')[0]}`];
    const answer = typeof found === 'function' ? found() : found;
    if (answer === undefined || answer instanceof Error) return new Response(JSON.stringify({ error: { code: answer ? 'conflict' : 'not_found', message: answer?.message ?? 'not found' } }), { status: answer ? 409 : 404 });
    return new Response(JSON.stringify({ data: answer }), { status: 200 });
  };
  return calls;
}

async function unlocked<T>(body: (key: any) => Promise<T>): Promise<T> {
  const key: any = await keyringFromHex('00112233445566778899aabbccddeeff'.repeat(2));
  setActiveVaultKey(key);
  try { return await body(key); } finally { setActiveVaultKey(null); }
}

test('the experiment fails closed and hides the nav item', () => {
  assert.equal(APPS_EXPERIMENT_KEY, 'apps');
  assert.ok(EXPERIMENTAL_FLAGS.some((f: any) => f.key === 'apps'));
  const nav = [{ path: '/apps' }, { path: '/projects' }];
  for (const [flags, isError, want] of [
    [undefined, false, 'loading'], [[], false, 'disabled'], [[{ key: 'apps', enabled: false }], false, 'disabled'],
    [[{ key: 'apps', enabled: true }, { key: 'apps', enabled: true }], false, 'disabled'], [[{ key: 'apps', enabled: true }], true, 'error'],
  ] as any) {
    assert.equal(resolveAppsAccess(flags, isError), want);
    assert.deepEqual(filterAppsNavEntries(nav, want), [{ path: '/projects' }]);
  }
  assert.deepEqual(filterAppsNavEntries(nav, resolveAppsAccess([{ key: 'apps', enabled: true }] as any, false)), nav);
  assert.equal(model.isAppsRoute('/apps/photos'), true);
  assert.equal(model.isAppsRoute('/appsettings'), false);
  assert.deepEqual(model.parseAppRoute('/apps/photos/data'), { ref: 'photos', tab: 'data' });
  assert.deepEqual(model.parseAppRoute('/apps/photos/access'), { ref: 'photos', tab: undefined });
});

test('status: stopping, scripts, offline machines and what may be opened', () => {
  assert.equal(model.runShown(null).label, 'Stopped');
  assert.equal(model.runShown(run({ desired: 'stopped' })).label, 'Stopping');
  assert.equal(model.runShown(run({ desired: 'stopped', status: 'stopped', finished_at: 'x' })).label, 'Stopped');
  assert.equal(model.scriptRunShown(run({ status: 'stopped', exit_code: 0, finished_at: 'x' })).label, 'Succeeded');
  assert.equal(model.scriptRunShown(run({ status: 'stopped', finished_at: 'x', stopped_by: { kind: 'user', id: 'u' } })).label, 'Stopped');
  // Who acted for the owner: an agent or an AI connection (MCP); the owner is not named.
  assert.equal(model.actorNote({ kind: 'mcp', id: 'mcpgrant_1' }), 'an AI connection');
  assert.equal(model.actorNote({ kind: 'agent', id: 'inst' }), 'an agent');
  assert.equal(model.actorNote({ kind: 'internal', id: 'u' }), '');
  assert.equal(model.runActorsText(run()), '');
  assert.equal(model.runActorsText(run({ started_by: { kind: 'mcp', id: 'g' }, stopped_by: { kind: 'agent', id: 'i' } })), 'Started by an AI connection. Stopped by an agent.');
  assert.equal(model.processShown('running', false).label, 'Machine offline');
  assert.equal(model.processShown('failed', false).label, 'Failed');
  const env = (r: any, url = 'https://x/') => ({ ...app().envs[0], run: r, url });
  assert.equal(model.openUrl(env(run())), 'https://x/');
  assert.equal(model.openUrl(env(run(), 'javascript:alert(1)')), '');
  assert.equal(model.openUrl(env(run({ status: 'stopped' }))), '');
  assert.equal(model.canStop(env(run({ status: 'failed' }))), false);
  // A failed run keeps its data busy until its processes are gone.
  assert.equal(model.isIdle([run({ status: 'failed' })]), false);
  assert.equal(model.isIdle([run({ status: 'failed', finished_at: 'x' })]), true);
  assert.match(model.reasonText('secret_missing', 'API_KEY'), /API_KEY/);
  assert.equal(model.reasonText('brand_new_code'), 'brand new code.');
});

test('a package says why it has no link', async () => {
  const { readPackage } = await import('../src/ui/api/endpoints/apps.ts');
  assert.equal(model.noLinkReason(readPackage(PKG)), '');
  assert.match(model.noLinkReason(readPackage({ ...PKG, processes: null })), /only scripts/);
  assert.match(model.noLinkReason(readPackage({ ...PKG, processes: [{ ...PKG.processes[0], expose: false }] })), /expose/);
});

test('secrets and files reach the Hub only sealed, and the plain inputs never hold one', async () => {
  await unlocked(async (key) => {
    const started = run({ run_id: 'apprun_2', script: 'load' });
    const calls = serve({ 'POST /apps/app_1/envs/prod/scripts/load/runs': { run: started, note: '' }, 'GET /bridges/brg/public-key': { unseal_boot_id: BOOT }, 'POST /app-runs/apprun_2/inputs': { accepted: true } });
    const defs: any = [{ name: 'title', type: 'text', label: 'Title' }, { name: 'token', type: 'secret', label: 'Token' }, { name: 'photo', type: 'file', label: 'Photo' }, { name: 'empty', type: 'file', label: 'Empty' }, { name: 'n', type: 'number', label: 'N' }];
    const big = new File([new Uint8Array(client.FILE_PART_BYTES + 3).fill(7)], 'a.png');
    await client.runScript(app(), 'prod', 'load', defs, { title: "it's", token: 'hunter2', photo: [{ name: 'a.png', sizeBytes: big.size, file: big }], empty: [{ name: 'b', sizeBytes: 0, file: new File([], 'b') }], n: '' });
    assert.deepEqual(JSON.parse(calls[0].body.inputs), { title: "it's", token: { secret: true }, photo: [{ name: 'a.png', size: big.size }], empty: [{ name: 'b', size: 0 }] });
    assert.ok(!JSON.stringify(calls).includes('hunter2'));
    const sent = calls.filter((c) => c.path.endsWith('/inputs'));
    const opened = await Promise.all(sent.map(async (c) => JSON.parse(await decryptVaultCommand(c.body.sealed, key))));
    assert.equal(opened.length, 4);
    for (const d of opened) {
      // The bridge accepts exactly these members (ctl_app_send_inputs).
      assert.deepEqual(Object.keys(d).sort(), ['app_id', 'boot_id', 'bridge_id', 'data', 'env_id', 'input', 'kind', 'name', 'nonce', 'offset', 'session_id', 'timestamp']);
      assert.ok(d.session_id === 'apprun_2' && d.bridge_id === 'brg' && d.boot_id === BOOT && d.env_id === 'appenv_p');
    }
    assert.deepEqual(opened.map((d) => [d.kind, d.input, d.offset]), [['app_run_secret', 'token', 0], ['app_run_file', 'photo', 0], ['app_run_file', 'photo', client.FILE_PART_BYTES], ['app_run_file', 'empty', 0]]);
    assert.equal(opened[0].data, 'hunter2');
    assert.equal(new Set(opened.map((d) => d.nonce)).size, 4);
  });
});

test('a run whose secret does not arrive is stopped, and the message does not repeat it', async () => {
  await unlocked(async () => {
    const calls = serve({ 'POST /apps/app_1/envs/prod/scripts/load/runs': { run: run({ run_id: 'apprun_3' }), note: '' }, 'GET /bridges/brg/public-key': new Error('offline'), 'POST /app-runs/apprun_3/stop': run() });
    await assert.rejects(client.runScript(app(), 'prod', 'load', PKG.scripts[0].inputs as any, { title: 't', token: 'hunter2' }), (e: Error) => /was stopped/.test(e.message) && !e.message.includes('hunter2'));
    assert.equal(calls.at(-1)!.path, '/app-runs/apprun_3/stop');
  });
  // Locked: nothing is started at all.
  const calls = serve({});
  await assert.rejects(client.runScript(app(), 'prod', 'load', PKG.scripts[0].inputs as any, { title: 't', token: 'hunter2' }), /Unlock/);
  await assert.rejects(client.putSecret(app(), 'prod', 'API_KEY', 'hunter2'), /Unlock/);
  assert.equal(calls.length, 0);
});

test('grants, secrets and volume deletions seal exactly what the bridge accepts', async () => {
  await unlocked(async (key) => {
    const calls = serve({
      'GET /bridges/brg/public-key': { unseal_boot_id: BOOT }, 'POST /apps/app_1/envs/prod/grants': { grants: [] }, 'POST /apps/app_1/envs/prod/grants/revoke': { grants: [] },
      'PUT /apps/app_1/envs/dev/secrets/API_KEY': {}, 'POST /apps/app_1/envs/prod/volumes/appvol_1/delete': {},
    });
    const open = async () => JSON.parse(await decryptVaultCommand(calls.at(-1)!.body.sealed, key));
    // A stored secret value is content, not an order.
    const openStored = async () => JSON.parse(await decryptVaultCommand(calls.at(-1)!.body.sealed, key));
    await client.approveGrant(app(), 'prod', { bridgeId: 'brg', path: '/src/photos', release: { kind: 'branch', ref: 'main' } });
    const grant = await open();
    assert.deepEqual(Object.keys(grant).sort(), ['app_id', 'boot_id', 'bridge_id', 'kind', 'manifest_path', 'nonce', 'project_id', 'project_path', 'ref', 'ref_kind', 'session_id', 'timestamp']);
    assert.ok(grant.kind === 'app_grant' && grant.session_id === 'appenv_p' && grant.project_path === '/src/photos' && Number.isInteger(grant.timestamp));
    await client.revokeGrant(app(), 'prod', 'brg');
    assert.deepEqual(Object.keys(await open()).sort(), ['app_id', 'boot_id', 'bridge_id', 'kind', 'nonce', 'session_id', 'timestamp']);
    await client.putSecret(app(), 'dev', 'API_KEY', 'hunter2');
    assert.deepEqual(await openStored(), { type: 'app_secret', app_id: 'app_1', env_id: 'appenv_d', name: 'API_KEY', value: 'hunter2' });
    assert.deepEqual(Object.keys(calls.at(-1)!.body), ['sealed']);
    await client.deleteVolume(app(), 'prod', { volume_id: 'appvol_1', env_id: 'appenv_p', name: 'db', bridge_id: 'brg' } as any, 'db');
    const order = await open();
    assert.deepEqual(Object.keys(order).sort(), ['app_id', 'boot_id', 'bridge_id', 'kind', 'name', 'nonce', 'session_id', 'timestamp']);
    assert.ok(order.kind === 'app_volume_delete' && order.session_id === 'appenv_p' && order.name === 'db');
    assert.ok(!JSON.stringify(calls).includes('hunter2'));
  });
});

test('Run again and a submitted form hold no secret and no file', () => {
  const defs: any = [...PKG.scripts[0].inputs, { name: 'photo', type: 'file', label: 'Photo' }];
  assert.deepEqual(model.valuesFromRun(defs, { title: 'hi', token: { secret: true }, photo: [{ name: 'a', size: 1 }], gone: 1 }), { title: 'hi', token: '', photo: [] });
  assert.deepEqual(model.withoutSecrets(defs, { title: 'hi', token: 'hunter2', photo: [{ name: 'a', sizeBytes: 1, file: new File(['x'], 'a') }] }), { title: 'hi', token: '', photo: [] });
});

test('an accepted card shows its link once and no cache gets it', async () => {
  const shown: string[] = [];
  const off = onAppLinkReveal((url: string) => shown.push(url));
  assert.deepEqual(takeAppLink({ id: 'card_1', app_link_url: TOKEN_URL }), { id: 'card_1' });
  assert.deepEqual(takeAppLink({ id: 'card_2' }), { id: 'card_2' });
  assert.deepEqual(shown, [TOKEN_URL]);

  const { configureStore } = await import('@reduxjs/toolkit');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const { cardsApi } = await import('../src/ui/api/endpoints/cards.ts') as any;
  const { acceptCard } = await import('../src/ui/services/attention/attentionActions.ts');
  serve({ 'POST /cards/card_1/accept': { id: 'card_1', app_link_url: TOKEN_URL } });
  const store = configureStore({ reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer }, middleware: (gdm: any) => gdm().concat(heimdallApi.middleware) });
  await store.dispatch(cardsApi.endpoints.acceptCard.initiate({ id: 'card_1' }));
  assert.deepEqual(await acceptCard('card_1'), { id: 'card_1' });
  assert.equal(shown.length, 3);
  assert.ok(!JSON.stringify(store.getState()).includes('applink_'));
  off();
});

// ── Rendered ──

async function rendered(body: (ui: { dom: any; store: any; render: (el: any) => Promise<void>; settle: (ms?: number) => Promise<void>; until: (done: () => unknown, what: string) => Promise<void>; $: (id: string) => any; type: (el: any, text: string) => Promise<void>; click: (el: any) => Promise<void> }) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!DOCTYPE html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/#/apps' });
  const g = globalThis as any;
  const names = ['window', 'document', 'HTMLElement', 'localStorage', 'fetch', 'Node', 'Element'];
  const prev = Object.fromEntries(names.map((n) => [n, g[n]]));
  const prevNavigator = Object.getOwnPropertyDescriptor(globalThis, 'navigator')!;
  for (const n of names) if (n !== 'fetch') g[n] = n === 'window' ? dom.window : (dom.window as any)[n];
  Object.defineProperty(dom.window.document, 'hidden', { value: false, configurable: true });
  // Plain timers: jsdom's frames still run after the window was closed.
  g.requestAnimationFrame = (dom.window as any).requestAnimationFrame = (done: (at: number) => void) => setTimeout(() => done(Date.now()), 0);
  g.cancelAnimationFrame = (dom.window as any).cancelAnimationFrame = (id: any) => clearTimeout(id);
  (dom.window as any).matchMedia ??= () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} });
  Object.defineProperty(globalThis, 'navigator', { value: dom.window.navigator, configurable: true });
  g.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const { Provider } = await import('react-redux');
  const { configureStore } = await import('@reduxjs/toolkit');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const { default: vaultReducer } = await import('../src/ui/store/vaultSlice.ts');
  const { default: toastReducer } = await import('../src/ui/store/toastSlice.ts');
  const actions: any[] = [];
  const store = configureStore({
    reducer: { vault: vaultReducer, toasts: toastReducer, chat: (s = { session: {} }) => s, [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (gdm: any) => gdm({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware, () => (next: any) => (a: any) => { actions.push(a); return next(a); }),
  });
  (store as any).actions = actions;
  const root = createRoot(dom.window.document.getElementById('root')!);
  const settle = (ms = 40) => React.act(async () => { await new Promise((r) => setTimeout(r, ms)); });
  const until = async (done: () => unknown, what: string) => {
    for (let i = 0; i < 80; i++) {
      try { if (done()) return; } catch { /* not there yet */ }
      await settle(25);
    }
    assert.fail(`never: ${what}\n${dom.window.document.body.textContent}`);
  };
  try {
    await body({
      dom, store, settle, until,
      render: async (el) => { await React.act(async () => { root.render(React.createElement(Provider, { store, children: el })); }); await settle(); },
      $: (id) => dom.window.document.querySelector(`[data-debug-id="${id}"]`),
      type: async (el, text) => {
        // react-dom may have been loaded before there was a window, and then hears no input event.
        const props = Object.keys(el).find((k) => k.startsWith('__reactProps$'))!;
        await React.act(async () => { el[props].onChange({ target: { value: text }, currentTarget: el }); });
      },
      click: async (el) => { await React.act(async () => { el.click(); }); await settle(); },
    });
  } finally {
    await React.act(async () => root.unmount());
    await settle(60); // what was batched to a frame
    store.dispatch(heimdallApi.util.resetApiState());
    await settle(60);
    dom.window.close();
    for (const n of names) g[n] = prev[n];
    Object.defineProperty(globalThis, 'navigator', prevNavigator);
  }
}

test('with the experiment off the route shows a notice and asks the Hub for nothing of Apps', async () => {
  const { default: AppsRoute } = await import(`${A}AppsRoute.tsx`);
  await rendered(async ({ render, $ }) => {
    const calls = serve({ 'GET /me/experiments': { experiments: [{ key: 'apps', enabled: false }] } });
    await render(React.createElement(AppsRoute, { path: '/apps/photos' }));
    assert.ok($('apps-unavailable-disabled'));
    assert.ok(!calls.some((c) => c.path.startsWith('/app')), JSON.stringify(calls));
  });
});

test('the list: empty, error, and an app event reads it again', async () => {
  const { AppsListPage } = await import(`${A}AppsListPage.tsx`);
  const { handleUserWsEvent } = await import('../src/ui/api/wsInvalidation.ts');
  await rendered(async ({ dom, store, render, until, $, click }) => {
    const text = () => dom.window.document.body.textContent;
    let apps: any = new Error('the Hub is busy');
    serve({ 'GET /apps': () => apps, 'GET /bridges': [{ bridge_id: 'brg', label: 'riverwood', status: 'offline' }], 'GET /apps/app_1/envs/prod/package': PKG });
    await render(React.createElement(AppsListPage));
    await until(() => /the Hub is busy/.test(text()), 'the error');
    apps = { apps: [] };
    await click($('apps-list-retry'));
    await until(() => /No apps yet/.test(text()), 'the empty list');
    apps = { apps: [app({ run: run(), status: 'running' })] };
    handleUserWsEvent(store.dispatch, { type: 'resource_changed', resource: 'app', resource_id: 'app_1', change: 'updated', summary: {} });
    await until(() => $('apps-row-app_1') && /riverwood is offline/.test(text()), 'the app and its offline machine');
  });
});

test('a start is followed by a fresh read, and a new link is in the dialog only until it is copied', async () => {
  const { AppDetailPage } = await import(`${A}AppDetailPage.tsx`);
  await rendered(async ({ dom, store, render, until, $, click }) => {
    let current = app();
    const links: any[] = [];
    serve({
      'GET /apps/photos': () => current, 'GET /apps/app_1/envs/prod/package': PKG, 'GET /apps/app_1/versions': { versions: [{ version_id: 'appver_1', number: 3, commit: COMMIT, source_ref: 'main', newest: true, created_at: '2026-12-01T10:00:00Z' }] },
      'GET /apps/app_1/envs/prod/links': () => ({ links }), 'GET /bridges': [{ bridge_id: 'brg', label: 'riverwood', status: 'online', runtime_connected: true }], 'GET /app-runs/apprun_1': run({ processes: [{ name: 'web', role: 'web', bridge_id: 'brg', session_id: 's', status: 'running', restart_count: 0 }] }),
      'GET /app-runs/apprun_1/logs': { lines: ['hello'], total_lines: 1 },
      'POST /apps/app_1/envs/prod/start': () => { current = app({ run: run(), status: 'running' }); return { run: run(), note: '' }; },
      'POST /apps/app_1/envs/prod/links': () => { const link = { link_id: 'applnk_1', env_id: 'appenv_p', state: 'active', created_at: '2026-12-01T10:00:00Z', expires_at: '', revoked_at: '', last_opened_at: '' }; links.push(link); return { link, url: TOKEN_URL }; },
      'POST /apps/app_1/envs/prod/links/applnk_1/revoke': () => { links[0].state = 'revoked'; return { revoked: true }; },
    });
    await render(React.createElement(AppDetailPage, { appRef: 'photos' }));
    await until(() => $('apps-who-can-open').textContent === 'Only you' && /None/.test($('apps-live-version').textContent), 'the stopped app');
    await click($('apps-start-app_1'));
    await until(() => $('apps-stop-app_1') && /v3/.test($('apps-live-version').textContent) && /hello/.test(dom.window.document.body.textContent), 'the started app and its output');

    await click($('apps-share-app_1'));
    await click($('apps-share-create-link'));
    await until(() => dom.window.document.body.textContent.includes('applink_secret') && /1 active link/.test($('apps-who-can-open').textContent), 'the new link');
    const everything = () => JSON.stringify(store.getState()) + JSON.stringify(store.actions) + JSON.stringify({ ...dom.window.localStorage }) + dom.window.location.href;
    assert.ok(!everything().includes('applink_'));
    let copied = '';
    Object.defineProperty(dom.window.navigator, 'clipboard', { value: { writeText: async (t: string) => { copied = t; } }, configurable: true });
    await click($('apps-link-copy'));
    assert.equal(copied, TOKEN_URL);
    assert.ok(!dom.window.document.body.textContent.includes('applink_'));
    await click($('apps-link-revoke-applnk_1'));
    await until(() => $('apps-who-can-open').textContent === 'Only you', 'no link');
    assert.ok(!everything().includes('applink_'));
    // Nothing of other sharing.
    assert.doesNotMatch(dom.window.document.body.textContent, /View as|Shared with me|Public|People/);
  });
});

test('app deletion previews dependent secrets, requires the slug, and can retry', async () => {
  const { AppDetailPage } = await import(`${A}AppDetailPage.tsx`);
  await rendered(async ({ dom, render, until, $, click, type }) => {
    const references = [{ app_id: 'app_2', slug: 'reports', env: 'dev', name: 'API_KEY' }];
    let attempts = 0;
    const calls = serve({
      'GET /apps/photos': () => ({ ...app(), deleting: attempts > 0 }), 'GET /apps/app_1/envs/prod/package': PKG,
      'GET /apps/app_1/versions': { versions: [] }, 'GET /apps/app_1/envs/prod/links': { links: [] },
      'GET /apps/app_1/deletion': { app_id: 'app_1', slug: 'photos', references,
        grants: [{ id: 'grant-old', env_id: 'env_p', bridge_id: 'brg_removed', removed: true }],
        volumes: [{ id: 'volume-old', env_id: 'env_p', bridge_id: 'brg_removed', name: 'data', removed: true }] },
      'DELETE /apps/app_1': () => ++attempts === 1 ? new Error('Volume db on bridge B is offline. Retry deletion.') : { deleted: true },
    });
    await render(React.createElement(AppDetailPage, { appRef: 'photos' }));
    await until(() => $('apps-delete'), 'Delete action');
    await click($('apps-delete'));
    await until(() => dom.window.document.body.textContent.includes('reports (dev) — API_KEY'), 'dependent secret list');
    assert.match(dom.window.document.body.textContent, /Data on those machines cannot be erased/);
    const action = () => $('apps-delete-action') as HTMLButtonElement;
    assert.equal(action().disabled, true);
    await type($('apps-delete-confirm'), 'Photos');
    assert.equal(action().disabled, true);
    assert.equal(attempts, 0);
    await type($('apps-delete-confirm'), 'photos');
    assert.equal(action().disabled, false);
    await click(action());
    await until(() => dom.window.document.body.textContent.includes('bridge B is offline'), 'retryable machine failure');
    await until(() => action() && !action().disabled, 'refreshed preview');
    await until(() => $('apps-delete')?.textContent === 'Resume deletion' && !$('apps-start-app_1'), 'pending app cannot start');
    await click(action());
    await until(() => !action() && dom.window.location.hash === '#/apps', 'return to Apps');
    assert.ok(!calls.some((c) => c.path === '/bridges/brg_removed/public-key'));
    assert.deepEqual(calls.filter((c) => c.method === 'DELETE').map((c) => c.body), [
      { confirm: 'photos', references, grants: [], volumes: [] },
      { confirm: 'photos', references, grants: [], volumes: [] },
    ]);
  });
});

test('typed secrets leave the form when they are used and are in no state', async () => {
  const { ScriptsTab } = await import(`${A}ScriptsTab.tsx`);
  const { SettingsTab } = await import(`${A}SettingsTab.tsx`);
  const { readPackage } = await import('../src/ui/api/endpoints/apps.ts');
  await unlocked(async () => rendered(async ({ dom, store, render, until, $, click, type }) => {
    const calls = serve({
      'GET /apps/app_1/envs/prod/package': PKG, 'GET /apps/app_1/envs/prod/runs': { runs: [] }, 'GET /bridges': [{ bridge_id: 'brg', label: 'riverwood', status: 'online', runtime_connected: true }], 'GET /bridges/brg/public-key': { unseal_boot_id: BOOT },
      'POST /apps/app_1/envs/prod/scripts/load/runs': { run: run({ run_id: 'apprun_4', script: 'load' }), note: '' }, 'POST /app-runs/apprun_4/inputs': { accepted: true },
      'GET /apps/app_1/envs/prod/grants': { grants: [{ bridge_id: 'brg', granted_at: '', state: 'grant_missing' }] }, 'GET /apps/app_1/envs/prod/secrets': { secrets: [] }, 'GET /apps/app_1/envs/prod/volumes': { volumes: [] },
      'GET /projects/prj': { project: { project_id: 'prj', name: 'P', bridge_paths: [{ bridge_id: 'brg', path: '/src/photos' }] } }, 'PUT /apps/app_1/envs/prod/secrets/API_KEY': { name: 'API_KEY', set: true },
    });
    await render(React.createElement(ScriptsTab, { app: app() }));
    await until(() => $('apps-input-title'), 'the form');
    await type($('apps-input-title'), 'hello');
    assert.equal($('apps-input-title').value, 'hello');
    await type($('apps-input-token'), 'hunter2');
    assert.equal($('apps-input-token').type, 'password');
    await React.act(async () => { $('apps-run-form').dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true })); });
    await until(() => calls.some((c) => c.path === '/app-runs/apprun_4/inputs'), 'the sealed input');
    assert.equal($('apps-input-token').value, '');
    assert.equal($('apps-input-title').value, 'hello');

    await render(React.createElement(SettingsTab, { app: app(), pkg: readPackage(PKG) }));
    await until(() => /Not approved/.test($('apps-grant-brg').textContent), 'the grant');
    await click($('apps-secret-set-API_KEY'));
    await type($('apps-secret-value'), 'hunter3');
    await React.act(async () => { $('apps-secret-value').form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true })); });
    await until(() => $('apps-secret-value') === null, 'the dialog closed');
    const put = calls.find((c) => c.method === 'PUT')!;
    assert.match(put.body.sealed, /^vault:v2:/);

    await click($('apps-grant-approve-brg'));
    await until(() => $('apps-approve-path').value === '/src/photos', 'the project path');
    const all = JSON.stringify(store.getState()) + JSON.stringify(store.actions) + JSON.stringify(calls) + JSON.stringify({ ...dom.window.localStorage }) + dom.window.document.body.innerHTML;
    assert.ok(!all.includes('hunter2') && !all.includes('hunter3'));
  }));
});

// ── Several machines ──

const TWO = [{ bridge_id: 'brg_r', label: 'riverwood', status: 'online', runtime_connected: true }, { bridge_id: 'brg_d', label: 'dawnstar', status: 'offline' }];
const SPLIT = {
  known: true, commit: COMMIT, scripts: null,
  processes: [
    { name: 'web', role: 'web', port: 'http', health: '/', restart: 'on-failure', needs: ['api'], secrets: null, volumes: null, expose: true },
    { name: 'api', role: 'api', port: 'http', health: '', restart: 'on-failure', needs: ['db'], secrets: null, volumes: null, expose: false },
    { name: 'db', role: 'data', port: 'pg', health: '', restart: 'on-failure', needs: null, secrets: null, volumes: ['pg'], expose: false },
  ],
};
const proc = (name: string, role: string, bridge: string) => ({ name, role, bridge_id: bridge, session_id: `s_${name}`, status: 'running', restart_count: 0, started_at: '', finished_at: '' });

test('several machines: reasons name the machine, and each need resolves to a machine', () => {
  const names: Record<string, string> = { brg_r: 'riverwood', brg_d: 'dawnstar' };
  const nameOf = (id: string) => names[id] ?? id;
  assert.equal(model.reasonText('bridge_offline', 'brg_d', nameOf), 'dawnstar is offline. The app goes on there when it is back.');
  assert.equal(model.reasonText('grant_missing', 'brg_d', nameOf), 'dawnstar is not approved to run this app. Approve it under Settings.');
  assert.equal(model.reasonText('commit_differs', 'brg_d', nameOf), 'dawnstar does not have the commit the other machines run. Push it, or fetch it there.');
  assert.equal(model.reasonText('bridge_without_streams', 'brg_d', nameOf), 'dawnstar is too old to reach the other machines of this app. Update its bridge.');
  assert.equal(model.reasonText('grant_expired', 'brg_d', nameOf), 'On dawnstar: The approval arrived too late or was used before. Approve it again.');
  // A build that failed on another machine, and details that are not machines.
  assert.equal(model.reasonText('build_failed', 'brg_d: npm ci failed', nameOf), 'build failed. (dawnstar: npm ci failed)');
  assert.equal(model.reasonText('restarting', 'api', nameOf), 'A process ended and is started again. (api)');
  assert.equal(model.reasonText('bridge_offline'), 'The machine is offline. It goes on when the machine is back.');

  const env = { ...app().envs[0], bindings: [{ role: 'api', bridge_id: 'brg_d' }, { role: 'data', bridge_id: 'brg_d' }], granted_on: ['brg_r', 'brg_d'] };
  // Before a start: bound roles where they are bound, the rest where the app starts (the first bound machine).
  // Bindings come sorted by role. The first process's role wins; without one, the first binding.
  assert.equal(model.startMachine(env), 'brg_d');
  const sorted = { ...env, bindings: [{ role: 'api', bridge_id: 'brg_d' }, { role: 'web', bridge_id: 'brg_r' }] };
  assert.equal(model.startMachine(sorted, 'web'), 'brg_r');
  assert.equal(model.startMachine(sorted, 'data'), 'brg_d');
  assert.equal(model.startMachine({ ...env, bindings: null }), '');
  assert.equal(model.startMachine({ ...env, bindings: null, granted_on: ['brg_r'] }), 'brg_r');
  assert.equal(model.startMachine({ ...env, run: run({ bridge_id: 'brg_r' }) }), 'brg_r');
  // Placed processes keep their machine, whatever the bindings say now.
  assert.equal(model.machineOfProcess('api', 'api', [proc('api', 'api', 'brg_r')], env.bindings, 'brg_r'), 'brg_r');
  assert.equal(model.machineOfProcess('web', 'web', [], env.bindings, 'brg_r'), 'brg_r');
  const where: Record<string, string> = { web: 'brg_r', api: 'brg_d', db: 'brg_d' };
  assert.deepEqual(model.needRoutes(['api'], 'brg_r', (n: string) => where[n]), [{ need: 'api', machine: 'brg_d', how: 'hub' }]);
  assert.deepEqual(model.needRoutes(['db'], 'brg_d', (n: string) => where[n]), [{ need: 'db', machine: 'brg_d', how: 'direct' }]);
  assert.deepEqual(model.needRoutes(['cache'], 'brg_d', () => ''), [{ need: 'cache', machine: '', how: 'unknown' }]);
  assert.deepEqual(model.runMachinesOf({ ...env, run: run({ bridge_id: 'brg_r' }) }), ['brg_r', 'brg_d']);
  assert.deepEqual(model.runMachinesOf(env), []);

  // The one-machine refusals of phase 1a are gone from the pages.
  const dir = path.join(REPO_ROOT, 'src/ui/components/apps');
  for (const name of fs.readdirSync(dir)) {
    assert.doesNotMatch(fs.readFileSync(path.join(dir, name), 'utf8'), /needs_other_machine|several_machines|must be on one machine|the one machine/, name);
  }
});

test('several machines: the processes, the service map and the reason show each machine', async () => {
  const { ProcessesTab } = await import(`${A}ProcessesTab.tsx`);
  const { StatusNote } = await import(`${A}AppActions.tsx`);
  const { readPackage } = await import('../src/ui/api/endpoints/apps.ts');
  await rendered(async ({ render, until, $ }) => {
    const open = run({ bridge_id: 'brg_r', status: 'degraded', reason: 'bridge_offline', reason_detail: 'brg_d' });
    const current = app({ run: open, status: 'degraded', bindings: [{ role: 'api', bridge_id: 'brg_d' }, { role: 'data', bridge_id: 'brg_d' }], granted_on: ['brg_r', 'brg_d'] });
    serve({ 'GET /bridges': TWO, 'GET /app-runs/apprun_1': { ...open, processes: [proc('web', 'web', 'brg_r'), proc('api', 'api', 'brg_d'), proc('db', 'data', 'brg_d')] } });
    await render(React.createElement(React.Fragment, null, React.createElement(StatusNote, { app: current }), React.createElement(ProcessesTab, { app: current, pkg: readPackage(SPLIT) })));
    await until(() => /On riverwood/.test($('apps-service-web').textContent), 'the placed processes');
    assert.match($('apps-service-web-needs-api').textContent, /api: on dawnstar, through the Hub/);
    assert.match($('apps-service-api-needs-db').textContent, /db: on this machine, direct/);
    assert.match($('apps-service-api').textContent, /On dawnstar \(offline\)/);
    assert.match($('apps-process-api').textContent, /Machine offline/);
    assert.match($('apps-process-web').textContent, /Healthy.*On riverwood/);
    assert.match($('apps-service-map').parentElement.textContent, /through the Hub/);
    const body = (globalThis as any).document.body.textContent;
    assert.match(body, /dawnstar is offline\. The app goes on there when it is back\./);
    assert.doesNotMatch(body, /brg_/);
  });
});

test('several machines: a stopped app shows where the bindings would place each process', async () => {
  const { ProcessesTab } = await import(`${A}ProcessesTab.tsx`);
  const { readPackage } = await import('../src/ui/api/endpoints/apps.ts');
  await rendered(async ({ render, until, $ }) => {
    serve({ 'GET /bridges': TWO });
    // As the Hub lists them: by role, so web's binding is not the first one.
    const stopped = app({ bindings: [{ role: 'api', bridge_id: 'brg_d' }, { role: 'web', bridge_id: 'brg_r' }], granted_on: ['brg_r', 'brg_d'] });
    await render(React.createElement(ProcessesTab, { app: stopped, pkg: readPackage(SPLIT) }));
    await until(() => /Runs on riverwood/.test($('apps-service-web').textContent), 'the planned machines');
    assert.match($('apps-service-web-needs-api').textContent, /api: on dawnstar, through the Hub/);
    // db's role is not bound: it runs where the app starts, the machine of web (the first process), not of api.
    assert.match($('apps-service-db').textContent, /Runs on riverwood/);
    assert.match($('apps-service-api-needs-db').textContent, /db: on riverwood, through the Hub/);
  });
});

test('several machines: a binding the Hub refuses, or that its data rules out, says why under the role', async () => {
  const { SettingsTab } = await import(`${A}SettingsTab.tsx`);
  const { readPackage } = await import('../src/ui/api/endpoints/apps.ts');
  await rendered(async ({ render, until, $, click }) => {
    // What the field says about its control: its hint or error, as a screen reader hears it.
    const said = (el: any) => String(el.getAttribute('aria-describedby') ?? '').split(' ').map((id) => (globalThis as any).document.getElementById(id)?.textContent ?? '').join(' ');
    const current = app({ bindings: [{ role: 'data', bridge_id: 'brg_r' }], granted_on: ['brg_r'] });
    const calls = serve({
      'GET /bridges': TWO, 'GET /apps/app_1/envs/prod/runs': { runs: [] }, 'GET /apps/app_1/envs/prod/secrets': { secrets: [] },
      'GET /apps/app_1/envs/prod/volumes': { volumes: [{ volume_id: 'appvol_1', env_id: 'appenv_p', name: 'pg', bridge_id: 'brg_d', state: 'ready', created_at: '', updated_at: '' }] },
      'GET /apps/app_1/envs/prod/grants': { grants: [] }, 'GET /projects/prj': { project: { project_id: 'prj', name: 'P', bridge_paths: [] } },
      'PUT /apps/app_1/envs/prod/bindings/api': new Error('app binding bridge is not yours'),
      'GET /apps/photos': current, 'GET /apps/app_1': current,
    });
    await render(React.createElement(SettingsTab, { app: current, pkg: readPackage(SPLIT) }));
    await until(() => /Its data \(pg\) is on dawnstar\. A start is refused/.test(said($('apps-bind-data'))), 'the volume problem');
    assert.equal($('apps-bind-data').getAttribute('aria-invalid'), 'true');
    assert.doesNotMatch((globalThis as any).document.body.textContent, /one machine/);
    // jsdom has neither CSS.escape nor scrollIntoView, which the open list uses to show its option.
    (globalThis as any).CSS ??= { escape: (text: string) => text.replace(/[^\w-]/g, (c) => `\\${c}`) };
    (globalThis as any).Element.prototype.scrollIntoView ??= () => {};
    await click($('apps-bind-api'));
    await until(() => $('apps-bind-api-option-2'), 'the machines');
    await click($('apps-bind-api-option-2'));
    await until(() => /app binding bridge is not yours/.test(said($('apps-bind-api'))), 'the refusal under the role');
    assert.deepEqual(calls.find((c) => c.method === 'PUT')?.body, { bridge_id: 'brg_d' });
  });
});

test('no console output, no other sharing, and no simulated store in the shipped pages', () => {
  const dir = path.join(REPO_ROOT, 'src/ui/components/apps');
  for (const name of fs.readdirSync(dir)) {
    const text = fs.readFileSync(path.join(dir, name), 'utf8');
    assert.doesNotMatch(text, /console\.|localStorage|sessionStorage|appsMock|ViewerId|SharePolicy|ShareMode|build\.mutation/, name);
  }
  // Production CSS leaves out only the mock.
  assert.match(fs.readFileSync(path.join(REPO_ROOT, 'tailwind.config.js'), 'utf8'), /'!\.\/src\/ui\/dev\/appsMock\/\*\*\/\*', '!\.\/src\/ui\/dev\/appsDemo\*'/);
});
