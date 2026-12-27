// REQ-BUPD-3: Unit Tests for UI BridgesPanel Version Badges, Update Notifications, and Trigger Modal
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_bridges_panel_update_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';

import {
  formatBridgeVersion,
  formatLatestVersion,
  isBridgeUpdating,
  isUpdateUnavailableForTarget,
  updateAvailabilityLabel,
  shouldWarnActiveTasks,
  getActiveTaskCount,
  bridgeUpdateChoices,
  bridgeUpdateChoiceLabel,
} from '../src/ui/components/settings/bridgeUpdate.ts';

// Dynamic imports run after the harness registers its Vite-style module resolver.
const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
const { initialDeviceVaultState } = await import('../src/ui/store/deviceVaultSlice.ts');
// REQ-RKB-3 gates bridge setup and re-enroll on a recovery key; these flows assume one exists.
const withRecoveryKey = (state = { ...initialDeviceVaultState, hasRecoveryKey: true }) => state;
const { default: BridgesPanel } = await import('../src/ui/components/settings/BridgesPanel.tsx');
const { default: BridgeAutoUpdateToggle } = await import('../src/ui/components/settings/BridgeAutoUpdateToggle.tsx');
const { setActiveVaultKey, decryptVaultCommand } = await import('../src/ui/utils/vaultCrypto.ts');
const { keyringFromHex } = await import('./helpers/vaultTestKeyring.ts');

test('version selector sends the exact prerelease and requires renewed consent for a stable downgrade', async () => {
  const store = configureStore({ reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (defaults) => defaults().concat(heimdallApi.middleware), enhancers: (defaults) => defaults({ autoBatch: false }) });
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.example.test/', pretendToBeVisual: true });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({ window: dom.window, document: dom.window.document,
    HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, IS_REACT_ACT_ENVIRONMENT: true,
    CSS: { escape: (value: string) => value.replace(/[^\w-]/g, '\\$&') } })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  dom.window.HTMLElement.prototype.scrollIntoView = () => {};
  const choices = [
    { version: 'v0.5.70', prerelease: true, downgrade: false, artifact_available: true },
    { version: 'v0.5.69', prerelease: true, downgrade: false, artifact_available: false },
    { version: 'v0.5.60', prerelease: false, downgrade: true, artifact_available: true },
  ];
  const bridge = { bridge_id: 'bridge-online', label: 'Online bridge', status: 'online', runtime_connected: true,
    version: '0.5.67', latest_version: '0.5.60', update_choices: choices };
  const previousFetch = globalThis.fetch;
  const updates: any[] = [];
  const key: any = await keyringFromHex('00112233445566778899aabbccddeeff'.repeat(2));
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const path = new URL(String(input), 'https://hub.example.test').pathname;
    if (path.endsWith('/public-key')) return Response.json({ data: { unseal_boot_id: '0a1b2c3d4e5f60718293a4b5c6d7e8f9' } });
    if (path.endsWith('/update') && init.method === 'POST') {
      updates.push(JSON.parse(init.body));
      return Response.json({ data: { status: 'dispatched' } });
    }
    if (path === '/api/v1/bridges') return Response.json({ data: [bridge] });
    if (path.endsWith('/provider-status')) return Response.json({ data: { providers: [], extension_commands: [] } });
    if (path.includes('pending')) return Response.json({ data: [] });
    if (path.includes('telemetry')) return Response.json({ data: { enabled: false } });
    if (path.includes('/events')) return Response.json({ data: { events: [] } });
    if (path.endsWith('/auto-update')) return Response.json({ data: { enabled: true } });
    throw new Error(`Unexpected request: ${init.method || 'GET'} ${path}`);
  }) as typeof fetch;
  const root = createRoot(dom.window.document.getElementById('root')!);
  const query = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement;
  const click = async (id: string) => { assert.ok(query(id), id); await act(async () => query(id).click()); };
  const choose = async (text: string) => {
    await click('settings-bridge-update-target-bridge-online');
    const option = Array.from(dom.window.document.querySelectorAll('[role="option"]')).find((node) => node.textContent?.includes(text)) as HTMLElement;
    assert.ok(option, text);
    await act(async () => option.click());
  };
  try {
    await act(async () => root.render(React.createElement(Provider, { store, children: React.createElement(BridgesPanel) })));
    await click('settings-bridge-card-bridge-online');
    assert.equal(query('settings-bridge-update-btn-bridge-online'), null, 'no newer stable release: no Update button until a version is picked');
    assert.match(query('settings-bridge-update-bridge-online').textContent || '', /v0\.5\.67/);
    await click('settings-bridge-update-versions-bridge-online');
    const target = () => query('settings-bridge-update-target-bridge-online');
    assert.match(target().textContent || '', /v0.5.70.*Prerelease/);
    assert.equal(query('settings-bridge-downgrade-confirm'), null);
    await click('settings-bridge-update-btn-bridge-online');
    assert.deepEqual(updates[0], { target_version: 'v0.5.70', force: false, allow_downgrade: false, update_extensions: true, drain_timeout_seconds: 60 });
    await click('settings-bridge-update-versions-bridge-online');
    await click('settings-bridge-update-target-bridge-online');
    const options = Array.from(dom.window.document.querySelectorAll('[role="option"]')) as HTMLElement[];
    assert.equal(options.length, 3);
    const unavailable = options.find((node) => node.textContent?.includes('v0.5.69'))!;
    assert.equal(unavailable.getAttribute('aria-disabled'), 'true');
    await act(async () => unavailable.click());
    assert.match(target().textContent || '', /v0.5.70/);
    const stable = options.find((node) => node.textContent?.includes('v0.5.60'))!;
    await act(async () => stable.click());
    assert.match(target().textContent || '', /Latest stable.*Downgrade/);
    assert.equal((query('settings-bridge-update-btn-bridge-online') as HTMLButtonElement).disabled, true);
    await click('settings-bridge-update-btn-bridge-online');
    assert.equal(updates.length, 1, 'no request before explicit downgrade consent');
    await click('settings-bridge-downgrade-confirm');
    assert.equal((query('settings-bridge-update-btn-bridge-online') as HTMLButtonElement).disabled, false);
    await choose('v0.5.70');
    await choose('v0.5.60');
    assert.equal((query('settings-bridge-downgrade-confirm') as HTMLInputElement).checked, false, 'changing targets clears consent');
    await click('settings-bridge-downgrade-confirm');
    // A locked device cannot seal the downgrade: nothing is sent.
    await click('settings-bridge-update-btn-bridge-online');
    assert.equal(updates.length, 1, 'a locked device sends no unsealed downgrade');
    assert.match(query('settings-bridge-update-bridge-online').textContent || '', /Unlock this device/);
    setActiveVaultKey(key);
    await click('settings-bridge-update-bridge-online-dismiss');
    await click('settings-bridge-update-btn-bridge-online');
    // Sealing is asynchronous (WebCrypto): wait for the request.
    for (let i = 0; i < 100 && updates.length < 2; i++) {
      await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
    }
    const { sealed_op, ...downgrade } = updates[1];
    assert.deepEqual(downgrade, { target_version: 'v0.5.60', force: false, allow_downgrade: true, update_extensions: true, drain_timeout_seconds: 60 });
    // The bridge installs only the version sealed here, for this bridge.
    const doc = JSON.parse(await decryptVaultCommand(sealed_op, key));
    assert.equal(doc.kind, 'bridge_update_downgrade');
    assert.equal(doc.bridge_id, 'bridge-online');
    assert.equal(doc.session_id, 'bridge-online');
    assert.deepEqual(doc.params, { target_version: 'v0.5.60' });
    await click('settings-bridge-update-versions-bridge-online');
    await choose('v0.5.60');
    assert.equal((query('settings-bridge-downgrade-confirm') as HTMLInputElement).checked, false, 'reopening clears consent');
  } finally {
    setActiveVaultKey(null);
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    globalThis.fetch = previousFetch;
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete (globalThis as any)[key];
    }
  }
});

test('empty release lists never fall back to an unrelated latest target', () => {
  assert.deepEqual(bridgeUpdateChoices({ latest_version: '1.0.0', update_choices: [] }), []);
  assert.deepEqual(bridgeUpdateChoices({}), []);
  assert.match(bridgeUpdateChoiceLabel({ version: 'v1.0.0', prerelease: false, downgrade: true, artifact_available: true }), /^v1.0.0 · Latest stable · Downgrade$/);
});

test('automatic updates read and persist only the selected bridge, preserving errors and offline state', async () => {
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.example.test/' });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({ window: dom.window, document: dom.window.document,
    HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, IS_REACT_ACT_ENVIRONMENT: true })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  const previousFetch = globalThis.fetch;
  const requests: Array<{ path: string; method: string; body: any }> = [];
  let rejectSave = false;
  const key: any = await keyringFromHex('00112233445566778899aabbccddeeff'.repeat(2));
  globalThis.fetch = (async (input: any, init: any = {}) => {
    if (String(input).endsWith('/public-key')) return Response.json({ data: { unseal_boot_id: '0a1b2c3d4e5f60718293a4b5c6d7e8f9' } });
    requests.push({ path: String(input), method: init.method || 'GET', body: init.body ? JSON.parse(init.body) : null });
    if (rejectSave && init.method === 'PUT') return Response.json({ error: { message: 'Cannot save config' } }, { status: 500 });
    return Response.json({ data: { enabled: init.body ? JSON.parse(init.body).enabled : true } });
  }) as typeof fetch;
  const root = createRoot(dom.window.document.getElementById('root')!);
  const toggle = () => dom.window.document.querySelector('[role="switch"]') as HTMLButtonElement;
  try {
    await act(async () => { root.render(React.createElement(BridgeAutoUpdateToggle, { bridgeId: 'account-a', online: true })); });
    assert.equal(toggle().getAttribute('aria-checked'), 'true');
    // WCAG 2.5.3: the switch is named by its visible label, nothing else.
    assert.equal(toggle().hasAttribute('aria-label'), false);
    assert.equal(dom.window.document.getElementById(toggle().getAttribute('aria-labelledby')!)?.textContent, 'Automatic updates');
    // Locked device: nothing is sent, the user is told to unlock.
    await act(async () => { toggle().click(); });
    assert.equal(toggle().getAttribute('aria-checked'), 'true');
    assert.equal(requests.length, 1, 'a locked device sends no unsealed change');
    assert.match(dom.window.document.querySelector('[role="alert"]')!.textContent || '', /Unlock this device/);
    setActiveVaultKey(key);
    await act(async () => { toggle().click(); });
    // Sealing is asynchronous (WebCrypto): wait for the save to settle.
    for (let i = 0; i < 100 && toggle().getAttribute('aria-checked') !== 'false'; i++) {
      await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
    }
    assert.equal(toggle().getAttribute('aria-checked'), 'false');
    const { sealed_op, ...rest } = requests[1].body;
    assert.deepEqual({ ...requests[1], body: rest }, { path: '/api/v1/bridges/account-a/auto-update', method: 'PUT', body: { enabled: false } });
    // The bridge applies the value from this seal, bound to this bridge and kind.
    const doc = JSON.parse(await decryptVaultCommand(sealed_op, key));
    assert.equal(doc.kind, 'auto_update_config');
    assert.equal(doc.bridge_id, 'account-a');
    assert.equal(doc.session_id, 'account-a');
    assert.deepEqual(doc.params, { enabled: false });
    rejectSave = true;
    await act(async () => { toggle().click(); });
    for (let i = 0; i < 100 && !/Cannot save config/.test(dom.window.document.querySelector('[role="alert"]')?.textContent || ''); i++) {
      await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
    }
    assert.equal(toggle().getAttribute('aria-checked'), 'false', 'failed save preserves the confirmed value');
    assert.match(dom.window.document.querySelector('[role="alert"]')!.textContent || '', /Cannot save config/);
    const count = requests.length;
    await act(async () => { root.render(React.createElement(BridgeAutoUpdateToggle, { bridgeId: 'account-b', online: false })); });
    assert.equal(toggle().disabled, true);
    assert.equal(requests.length, count, 'offline bridge receives no request');
    assert.ok(requests.every((request) => request.path.includes('/account-a/')), 'no other account is changed');
  } finally {
    setActiveVaultKey(null);
    await act(async () => root.unmount());
    globalThis.fetch = previousFetch;
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete (globalThis as any)[key];
    }
  }
});

// ---------------------------------------------------------------------------
// 1. Version Formatting and Update Predicates (REQ-BUPD-3)
// ---------------------------------------------------------------------------

test('formatBridgeVersion correctly formats version and commit sha variants', () => {
  assert.equal(
    formatBridgeVersion({ version: '0.1.0', commit_sha: 'a57c83d9' }),
    'v0.1.0 (a57c83d9)',
    'Should format full version with commit sha in parentheses',
  );
  assert.equal(
    formatBridgeVersion({ version: '0.1.0' }),
    'v0.1.0',
    'Should format version without commit sha',
  );
  assert.equal(
    formatBridgeVersion({ commit_sha: 'a57c83d9' }),
    'a57c83d9',
    'Should format commit sha without version prefix',
  );
  assert.equal(
    formatBridgeVersion({ commit_sha: 'a57c83d912345678' }),
    'a57c83d9',
    'Should slice commit sha to 8 characters',
  );
  assert.equal(
    formatBridgeVersion(null),
    '',
    'Should return empty string for null bridge',
  );
  assert.equal(
    formatBridgeVersion(undefined),
    '',
    'Should return empty string for undefined bridge',
  );
  assert.equal(
    formatBridgeVersion({}),
    '',
    'Should return empty string when neither version nor commit is present',
  );
});

test('formatLatestVersion correctly formats latest version indicator', () => {
  assert.equal(
    formatLatestVersion({ latest_version: '0.2.0', latest_commit_sha: '796bfb57' }),
    'v0.2.0 (796bfb57)',
    'Should format latest version with commit sha',
  );
  assert.equal(
    formatLatestVersion({ latest_version: '0.2.0' }),
    'v0.2.0',
    'Should format latest version without commit sha',
  );
  assert.equal(
    formatLatestVersion({}),
    'latest',
    'Should default to latest when no version is provided',
  );
  assert.equal(
    formatLatestVersion(null),
    'latest',
    'Should default to latest for null bridge',
  );
});

// REQ-T13-4: a release without a bundle for the bridge's target (e.g. a
// termux-arm64 bridge on a release that only ships linux-arm64) is shown as
// "not available for <target>", never as an installable update.
test('update availability copy names the target when no bundle exists for it', () => {
  const termux = { update_available: true, update_artifact_available: false, latest_version: '0.3.30', target: 'termux-arm64' };
  assert.equal(isUpdateUnavailableForTarget(termux), true);
  assert.equal(updateAvailabilityLabel(termux), 'v0.3.30 not available for termux-arm64');
  assert.equal(
    updateAvailabilityLabel({ ...termux, target: '' }),
    'v0.3.30 not available for this target',
  );
  const installable = { ...termux, update_artifact_available: true };
  assert.equal(isUpdateUnavailableForTarget(installable), false);
  assert.equal(updateAvailabilityLabel(installable), 'Update available: v0.3.30');
  // Hubs that predate the field omit it: keep the existing behaviour.
  assert.equal(isUpdateUnavailableForTarget({ update_available: true }), false);
  assert.equal(isUpdateUnavailableForTarget({ update_available: false, update_artifact_available: false }), false);
  assert.equal(isUpdateUnavailableForTarget(null), false);
});

test('isBridgeUpdating identifies active update stages', () => {
  assert.equal(isBridgeUpdating({ update_status: 'downloading' }), true);
  assert.equal(isBridgeUpdating({ update_status: 'validating' }), true);
  assert.equal(isBridgeUpdating({ update_status: 'restarting' }), true);

  assert.equal(isBridgeUpdating({ update_status: 'idle' }), false);
  assert.equal(isBridgeUpdating({ update_status: 'healthy' }), false);
  assert.equal(isBridgeUpdating({ update_status: 'complete' }), false);
  assert.equal(isBridgeUpdating({ update_status: 'failed' }), false);
  assert.equal(isBridgeUpdating({}), false);
  assert.equal(isBridgeUpdating(null), false);
});

test('shouldWarnActiveTasks and getActiveTaskCount detect running agent instances', () => {
  assert.equal(shouldWarnActiveTasks({ active_instance_count: 3 }), true);
  assert.equal(getActiveTaskCount({ active_instance_count: 3 }), 3);

  assert.equal(shouldWarnActiveTasks({ instance_count: 1 }), true);
  assert.equal(getActiveTaskCount({ instance_count: 1 }), 1);

  assert.equal(shouldWarnActiveTasks({ active_instance_count: 0 }), false);
  assert.equal(getActiveTaskCount({ active_instance_count: 0 }), 0);

  assert.equal(shouldWarnActiveTasks({}), false);
  assert.equal(getActiveTaskCount({}), 0);
});


// ---------------------------------------------------------------------------
// 2. Web BridgesPanel (REQ-ENR-11 / F29): no window.odinApi.bridgeManager, so
//    there is no "This machine" card and no Uninstall / Revoke / Archive: each
//    installed bridge offers Update (and Rename) only.
// ---------------------------------------------------------------------------

test('web BridgesPanel lists installed bridges with Update and Rename only (no This machine card or removal)', async () => {
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.example.test/', pretendToBeVisual: true });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({
    window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node, IS_REACT_ACT_ENVIRONMENT: true,
  })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  assert.equal((dom.window as any).odinApi, undefined, 'web harness has no Electron bridge manager');
  const previousFetch = globalThis.fetch;
  const requests: Array<{ path: string; method: string }> = [];
  const bridges = [
    { bridge_id: 'bridge-online', label: 'Online bridge', status: 'online', runtime_connected: true,
      version: '0.4.30', latest_version: '0.4.31', latest_source: 'override', update_available: true, update_artifact_available: true,
      update_warning: 'Operator pin 0.4.31 is older than promoted release 0.4.32' },
    { bridge_id: 'bridge-offline', label: 'Offline bridge', status: 'offline', version: '0.4.30',
      latest_version: '0.4.31', latest_source: 'manifest', update_fallback_reason: 'cannot resolve promoted releases: HTTP 503' },
  ];
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const path = new URL(String(input), 'https://hub.example.test').pathname;
    const method = init.method || 'GET';
    requests.push({ path, method });
    if (path === '/api/v1/bridges') return Response.json({ data: bridges });
    if (path.endsWith('/provider-status')) return Response.json({ data: { providers: [], extension_commands: [] } });
    if (path.includes('pending')) return Response.json({ data: [] });
    if (path.includes('telemetry')) return Response.json({ data: { enabled: false } });
    if (path.includes('/events')) return Response.json({ data: { events: [] } });
    throw new Error(`Unexpected request: ${method} ${path}`);
  }) as typeof fetch;
  const store = configureStore({
    reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (defaults) => defaults().concat(heimdallApi.middleware),
    enhancers: (defaults) => defaults({ autoBatch: false }),
  });
  const root = createRoot(dom.window.document.getElementById('root')!);
  const doc = dom.window.document;
  const query = (id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  try {
    await act(async () => {
      root.render(React.createElement(Provider, { store, children: React.createElement(BridgesPanel) }));
    });
    assert.ok(query('settings-bridges-panel'));
    assert.equal(query('settings-this-machine-card'), null, 'no This machine card on the web');
    assert.equal(doc.querySelector('[data-debug-id^="settings-bridge-wizard"]'), null);
    assert.match(query('settings-bridges-list')!.textContent || '', /Your bridges \(2\)/);
    assert.equal(query('settings-bridges-global-telemetry'), null, 'the telemetry default lives in Account');
    for (const bridge of bridges) {
      const id = bridge.bridge_id;
      assert.ok(query(`settings-bridge-card-${id}`), `card for ${id}`);
      await act(async () => query(`settings-bridge-card-${id}`)!.click());
      assert.ok(query(`settings-bridge-row-${id}`), `detail for ${id}`);
      // Only the bridge with an available release offers Update.
      if (id === 'bridge-online') assert.equal((query(`settings-bridge-update-btn-${id}`) as HTMLButtonElement).disabled, false);
      else assert.equal(query(`settings-bridge-update-btn-${id}`), null);
      assert.ok(query(`settings-bridge-rename-btn-${id}`));
      if (id === 'bridge-online') {
        // The update warning sits with the update, outside the collapsed Diagnostics.
        assert.match(query(`settings-bridge-update-warning-${id}`)!.textContent || '', /Operator pin 0\.4\.31 is older than promoted release 0\.4\.32/);
      } else {
        await act(async () => query(`settings-bridge-diagnostics-toggle-${id}`)!.click());
        const diagnostics = query(`settings-bridge-diagnostics-${id}`)!;
        assert.match(diagnostics.textContent || '', /The release list could not be checked/);
        assert.doesNotMatch(diagnostics.textContent || '', /cannot resolve promoted releases/, 'the raw lookup error is a tooltip, not copy');
      }
      assert.equal(doc.querySelector('[data-debug-id^="settings-bridge-uninstall-"]'), null, 'no Uninstall / Revoke on the web');
      assert.equal(doc.querySelector('[data-debug-id^="settings-bridge-archive-"]'), null);
      await act(async () => query('settings-bridges-back')!.click());
    }
    assert.equal(requests.filter((r) => r.method !== 'GET').length, 0);
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    globalThis.fetch = previousFetch;
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete (globalThis as any)[key];
    }
  }
});

// ---------------------------------------------------------------------------
// 3. Electron "This machine" card: Retry repeats the operation that failed
//    (with its options), and a non-setup failure reads as that operation's own
//    failure, not as a wizard step.
// ---------------------------------------------------------------------------

test('ThisMachineCard retries a failed Re-enroll as Re-enroll and labels the failure by operation', async () => {
  const { default: ThisMachineCard } = await import('../src/ui/components/settings/ThisMachineCard.tsx');
  const previousFetch = globalThis.fetch;
  globalThis.fetch = (async () => Response.json({ data: { bridges: [{ bridge_id: 'brg_this' }] } })) as typeof fetch;
  const store = configureStore({ reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer, deviceVault: withRecoveryKey },
    middleware: (defaults) => defaults().concat(heimdallApi.middleware), enhancers: (defaults) => defaults({ autoBatch: false }) });
  const renderCard = (props: any) => React.createElement(Provider, { store, children: React.createElement(ThisMachineCard, props) });

  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.example.test/', pretendToBeVisual: true });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({
    window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node, IS_REACT_ACT_ENVIRONMENT: true,
  })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  const runs: Array<{ kind: string; options: any }> = [];
  const selectedUpdates: string[] = [];
  let listener: ((event: any) => void) | null = null;
  const manager: any = {
    getConfig: async () => ({ ok: true, supported: true, platform: 'linux', hubUrl: 'https://hub.example.test', defaultHubUrl: 'https://hub.example.test', bundledVersion: '' }),
    setHubUrl: async () => ({ ok: true }),
    getStatus: async () => ({ hub: 'https://hub.example.test', profile: '', supported: true, busy: false, operation: '', installed: true, state: 'connected', bridge_id: 'brg_this', error: '' }),
    list: async () => ({ ok: true, profiles: [{ installed: true, state: 'connected', hub: 'https://hub.example.test', profile: '', bridge_id: 'brg_this' }] }),
    run: async (kind: string, _target: any, options: any) => { runs.push({ kind, options }); return { ok: true }; },
    cancel: async () => ({ ok: true }),
    openLog: async () => ({ ok: true }),
    onEvent: (callback: (event: any) => void) => { listener = callback; return () => { listener = null; }; },
  };
  const root = createRoot(dom.window.document.getElementById('root')!);
  const doc = dom.window.document;
  const query = (id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  const click = async (id: string) => {
    const element = query(id);
    assert.ok(element, `${id} is rendered`);
    await act(async () => { element!.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true })); });
  };
  try {
    await act(async () => { root.render(renderCard({ manager, onUpdate: (id: string) => selectedUpdates.push(id) })); });
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 0)); });
    await click('settings-this-machine-update-btn');
    assert.deepEqual(selectedUpdates, ['brg_this'], 'local Update opens the shared selector for the linked bridge');
    assert.deepEqual(runs, [], 'selection does not start a desktop latest-release operation');
    await click('settings-this-machine-reenroll-btn');
    await click('settings-this-machine-confirm-ok');
    assert.deepEqual(runs, [{ kind: 'reenroll', options: { bridgeId: 'brg_this', inAppApproval: true } }]);
    await act(async () => { listener!({ type: 'error', message: 'enrollment was not approved', step: 'enroll' }); });
    assert.match(query('settings-bridge-wizard-result')!.textContent || '', /Re-enrollment failed: enrollment was not approved/);
    assert.doesNotMatch(query('settings-bridge-wizard-result')!.textContent || '', /Failed at/);
    assert.equal(query('settings-bridge-wizard'), null, 'the setup wizard is not shown for a re-enroll');
    await click('settings-bridge-wizard-retry');
    assert.deepEqual(runs[1], { kind: 'reenroll', options: { bridgeId: 'brg_this', inAppApproval: true } }, 'Retry repeats the re-enroll, not an update');
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    globalThis.fetch = previousFetch;
    (await import('../src/ui/bridge/desktopBridgeSession.ts')).resetDesktopBridgeSessionForTests();
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete (globalThis as any)[key];
    }
  }
});

test('ThisMachineCard: account B detects account A\'s profile but cannot manage it', async () => {
  const { default: ThisMachineCard } = await import('../src/ui/components/settings/ThisMachineCard.tsx');
  const previousFetch = globalThis.fetch;
  globalThis.fetch = (async () => Response.json({ data: { bridges: [{ bridge_id: 'brg_this' }] } })) as typeof fetch;
  const store = configureStore({ reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (defaults) => defaults().concat(heimdallApi.middleware), enhancers: (defaults) => defaults({ autoBatch: false }) });
  const renderCard = (props: any) => React.createElement(Provider, { store, children: React.createElement(ThisMachineCard, props) });

  // The run session is module state; start without the previous test's run.
  (await import('../src/ui/bridge/desktopBridgeSession.ts')).resetDesktopBridgeSessionForTests();
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.example.test/', pretendToBeVisual: true });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({
    window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node, IS_REACT_ACT_ENVIRONMENT: true,
  })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  const runs: Array<{ kind: string; target: any; options: any }> = [];
  const statusTargets: any[] = [];
  const profileA = { installed: true, state: 'connected', hub: 'https://hub.example.test', profile: 'p1', enrolled: true, service: 'heimdall-bridge-hub-example-test_p1', bridge_id: 'brg_a' };
  const manager: any = {
    getConfig: async () => ({ ok: true, supported: true, platform: 'linux', hubUrl: 'https://hub.example.test', defaultHubUrl: 'https://hub.example.test', bundledVersion: '' }),
    setHubUrl: async () => ({ ok: true }),
    getStatus: async (target: any) => { statusTargets.push(target); return { supported: true, busy: false, operation: '', ...profileA, error: '' }; },
    list: async () => ({ ok: true, profiles: [profileA] }),
    run: async (kind: string, target: any, options: any) => { runs.push({ kind, target, options }); return { ok: true }; },
    cancel: async () => ({ ok: true }),
    openLog: async () => ({ ok: true }),
    onEvent: () => () => undefined,
  };
  const root = createRoot(dom.window.document.getElementById('root')!);
  const doc = dom.window.document;
  const query = (id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  try {
    globalThis.fetch = (async () => Response.json({ data: { bridges: [{ bridge_id: 'brg_b_elsewhere' }] } })) as typeof fetch;
    await act(async () => { root.render(renderCard({ manager })); });
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 0)); });
    assert.deepEqual(statusTargets, [], "A's profile status is never queried for B");
    assert.equal(query('settings-this-machine-update-btn'), null);
    assert.equal(query('settings-this-machine-uninstall-btn'), null);
    assert.doesNotMatch(doc.body.textContent || '', /brg_a/);
    await act(async () => query('settings-this-machine-open-setup-btn')!.click());
    assert.equal(dom.window.location.hash, '#/setup', 'the wizard can be reopened after the first-run flag was remembered');
    await act(async () => query('settings-this-machine-setup-btn')!.click());
    assert.equal(query('settings-detected-profiles-p1'), null, 'other accounts are hidden by default');
    await act(async () => query('settings-detected-profiles-show-others')!.click());
    assert.match(query('settings-detected-profiles-p1')!.textContent || '', /p1.*Not linked to this account/);
    assert.equal(query('settings-this-machine-uninstall-btn'), null, 'revealing inventory does not grant lifecycle controls');
    assert.equal(dom.window.location.hash, '#/setup', 'Install opens the full wizard for profile selection');
    assert.equal(query('settings-local-bridge-flow'), null);
    assert.deepEqual(runs, [], 'opening the wizard does not start installation');
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    globalThis.fetch = previousFetch;
    (await import('../src/ui/bridge/desktopBridgeSession.ts')).resetDesktopBridgeSessionForTests();
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete (globalThis as any)[key];
    }
  }
});
