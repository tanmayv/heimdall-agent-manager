// REQ-BRR-3/4/5/6: Settings › Bridges › Restart bridge.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_bridge_restart_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';

import {
  BRIDGE_RESTART_TIMEOUT_MS,
  RESTART_GENERIC_FAILURE,
  RESTART_NOT_SERVICE,
  RESTART_OFFLINE,
  RESTART_UPDATE_REQUIRED,
  RESTART_UPDATING,
  bridgeRestartAvailability,
  bridgeRestartPhase,
  restartAgentsLine,
  restartErrorText,
} from '../src/ui/components/settings/bridgeRestart.ts';

const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
const { default: BridgesPanel } = await import('../src/ui/components/settings/BridgesPanel.tsx');
const { setActiveVaultKey, decryptVaultCommand } = await import('../src/ui/utils/vaultCrypto.ts');
const { keyringFromHex } = await import('./helpers/vaultTestKeyring.ts');

test('restart is offered only to an online bridge that runs as a service, with one line saying why not', () => {
  assert.deepEqual(bridgeRestartAvailability({ restart_support: 'supported' }, true), { enabled: true, reason: '' });
  assert.equal(bridgeRestartAvailability({ restart_support: 'supported' }, false).reason, RESTART_OFFLINE);
  assert.equal(bridgeRestartAvailability({ restart_support: 'not_service' }, true).reason, RESTART_NOT_SERVICE);
  assert.equal(bridgeRestartAvailability({ restart_support: 'update_required' }, true).reason, RESTART_UPDATE_REQUIRED);
  assert.equal(bridgeRestartAvailability({}, true).reason, RESTART_UPDATE_REQUIRED, 'an older hub that does not report support');
  assert.equal(bridgeRestartAvailability({ restart_support: 'supported', update_status: 'downloading' }, true).reason, RESTART_UPDATING);
});

test('the card follows the record: restarting until the old process is seen gone, then back online, failed or timed out', () => {
  const t0 = 1_000_000;
  const asked = { startedAt: t0, seenDown: false };
  // Right after the click the cached record is still the old, idle process.
  assert.equal(bridgeRestartPhase({ update_status: 'idle' }, true, asked, t0 + 1000), 'restarting');
  assert.equal(bridgeRestartPhase({ update_status: 'bridge_restarting' }, true, { startedAt: t0, seenDown: true }, t0 + 5000), 'restarting');
  assert.equal(bridgeRestartPhase({ update_status: 'idle' }, false, { startedAt: t0, seenDown: true }, t0 + 9000), 'restarting');
  assert.equal(bridgeRestartPhase({ update_status: 'idle' }, true, { startedAt: t0, seenDown: true }, t0 + 15000), 'back_online');
  assert.equal(bridgeRestartPhase({ update_status: 'restart_failed' }, true, asked, t0 + 2000), 'failed');
  assert.equal(bridgeRestartPhase({ update_status: 'idle' }, false, { startedAt: t0, seenDown: true }, t0 + BRIDGE_RESTART_TIMEOUT_MS), 'timed_out');
  // Another tab's restart still shows as restarting here.
  assert.equal(bridgeRestartPhase({ update_status: 'bridge_restarting' }, true, { startedAt: 0, seenDown: false }, t0), 'restarting');
  assert.equal(bridgeRestartPhase({ update_status: 'idle' }, true, { startedAt: 0, seenDown: false }, t0), 'idle');
});

test('errors are plain lines: offline seals, raw codes and JSON never reach the card', () => {
  assert.equal(restartErrorText('Bridge brg_1 has not announced a boot id; it must be online to take a sealed command'), RESTART_OFFLINE);
  assert.equal(restartErrorText('invalid_vault_key'), RESTART_GENERIC_FAILURE);
  assert.equal(restartErrorText('{"code":"unprocessable_entity"}'), RESTART_GENERIC_FAILURE);
  assert.equal(restartErrorText(''), RESTART_GENERIC_FAILURE);
  const hub = "This bridge's version can't restart from here. Update the bridge, then try again.";
  assert.equal(restartErrorText(hub), hub);
  const bridge = 'The bridge didn\'t restart. Restart it on its machine with: ham-bridge service restart';
  assert.equal(restartErrorText(bridge), bridge);
  assert.equal(restartAgentsLine(0), 'No agents are running on it now.');
  assert.equal(restartAgentsLine(1), '1 agent is running on it now.');
  assert.equal(restartAgentsLine(3), '3 agents are running on it now.');
});

test('Restart bridge: confirm, sealed request, progress, back online; a refusal is shown as is', async () => {
  // Store before the browser (RTK captures requestAnimationFrame at creation).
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
  let bridge: any = { bridge_id: 'brg-mac', label: 'Mac mini', status: 'online', runtime_connected: true,
    version: '0.5.180', restart_support: 'supported', active_instance_count: 2, update_status: 'idle' };
  const posts: any[] = [];
  let refuse = '';
  const key: any = await keyringFromHex('00112233445566778899aabbccddeeff'.repeat(2));
  const previousFetch = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const path = new URL(String(input), 'https://hub.example.test').pathname;
    if (path.endsWith('/public-key')) return Response.json({ data: { unseal_boot_id: '0a1b2c3d4e5f60718293a4b5c6d7e8f9' } });
    if (path.endsWith('/restart') && init.method === 'POST') {
      posts.push(JSON.parse(init.body));
      if (refuse) return Response.json({ error: { code: 'unprocessable_entity', message: refuse } }, { status: 422 });
      bridge = { ...bridge, update_status: 'bridge_restarting', update_message: 'Restart requested' };
      return Response.json({ data: { command_id: 'cmd_rst_1', status: 'dispatched', joined: false } }, { status: 202 });
    }
    if (path === '/api/v1/bridges') return Response.json({ data: [bridge] });
    if (path.endsWith('/provider-status')) return Response.json({ data: { providers: [], extension_commands: [] } });
    if (path.includes('pending')) return Response.json({ data: [] });
    if (path.includes('telemetry')) return Response.json({ data: { enabled: false } });
    if (path.includes('/events')) return Response.json({ data: { events: [] } });
    if (path.endsWith('/auto-update')) return Response.json({ data: { enabled: true } });
    if (path.includes('semantic') || path.includes('search') || path.includes('browser') || path.includes('vault')) return Response.json({ data: {} });
    throw new Error(`Unexpected request: ${init.method || 'GET'} ${path}`);
  }) as typeof fetch;
  const root = createRoot(dom.window.document.getElementById('root')!);
  const query = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  const click = async (id: string) => { const node = query(id); assert.ok(node, id); await act(async () => node!.click()); };
  const settle = async (until: () => boolean, what: string) => {
    for (let i = 0; i < 200 && !until(); i++) await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
    assert.ok(until(), what);
  };
  const refetch = async () => {
    await act(async () => { await store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Bridges', id: 'LIST' }])); });
  };
  try {
    setActiveVaultKey(key);
    await act(async () => root.render(React.createElement(Provider, { store, children: React.createElement(BridgesPanel) })));
    await settle(() => !!query('settings-bridge-card-brg-mac'), 'bridge listed');
    await click('settings-bridge-card-brg-mac');
    const button = () => query('settings-bridge-restart-btn-brg-mac') as HTMLButtonElement;
    assert.ok(button(), 'Restart bridge is in the bridge page');
    assert.equal(button().disabled, false);

    // Cancel sends nothing.
    await click('settings-bridge-restart-btn-brg-mac');
    assert.match(query('settings-bridge-restart-dialog-brg-mac')?.textContent || '', /Restart Mac mini\?/);
    assert.match(query('settings-bridge-restart-dialog-brg-mac')?.textContent || '', /interrupted/);
    assert.equal(query('settings-bridge-restart-agents-brg-mac')?.textContent, '2 agents are running on it now.');
    await click('settings-bridge-restart-cancel-brg-mac');
    assert.equal(posts.length, 0, 'cancel sends nothing');

    // Confirm: one request, sealed on this device for this bridge.
    await click('settings-bridge-restart-btn-brg-mac');
    await click('settings-bridge-restart-confirm-brg-mac');
    await settle(() => posts.length === 1, 'restart requested');
    const doc = JSON.parse(await decryptVaultCommand(posts[0].sealed_op, key));
    assert.equal(doc.kind, 'bridge_restart');
    assert.equal(doc.bridge_id, 'brg-mac');
    assert.equal(doc.session_id, 'brg-mac');
    assert.deepEqual(doc.params, { restart: true });
    await refetch();
    await settle(() => !!query('settings-bridge-restart-progress-brg-mac'), 'progress shown');
    assert.equal(button().disabled, true, 'no second restart while one runs');

    // The bridge goes away, then the restarted process says hello.
    bridge = { ...bridge, status: 'offline', runtime_connected: false, update_message: 'Restarting the bridge service…' };
    await refetch();
    await settle(() => !!query('settings-bridge-restart-progress-brg-mac'), 'still restarting while offline');
    bridge = { ...bridge, status: 'online', runtime_connected: true, update_status: 'idle', update_message: '' };
    await refetch();
    await settle(() => !!query('settings-bridge-restart-done-brg-mac'), 'back online');
    assert.match(query('settings-bridge-restart-done-brg-mac')?.textContent || '', /Mac mini restarted and is back online/);

    // A refusal (here: the bridge stopped running as a service) is shown as the hub says it.
    refuse = "This bridge isn't running as a background service, so it can't restart itself. Restart it on its machine.";
    await click('settings-bridge-restart-btn-brg-mac');
    await click('settings-bridge-restart-confirm-brg-mac');
    await settle(() => !!query('settings-bridge-restart-error-brg-mac'), 'refusal shown');
    assert.equal(query('settings-bridge-restart-error-brg-mac')?.textContent?.includes(refuse), true);

    // The bridge's own failure report: plain copy, a status pill, and retry stays possible.
    bridge = { ...bridge, update_status: 'restart_failed', update_error: "Couldn't stop the terminal host, so nothing was restarted. Try again, or restart the bridge on its machine." };
    await refetch();
    await settle(() => !!query('settings-bridge-restart-failed-brg-mac'), 'failure shown');
    assert.match(query('settings-bridge-restart-failed-brg-mac')?.textContent || '', /Couldn't stop the terminal host/);
    assert.equal(button().disabled, false, 'a failed restart can be retried');

    // Not a service: disabled with the reason.
    bridge = { ...bridge, update_status: 'idle', update_error: '', restart_support: 'not_service' };
    await refetch();
    await settle(() => !!query('settings-bridge-restart-reason-brg-mac'), 'reason shown');
    assert.equal(button().disabled, true);
    assert.equal(query('settings-bridge-restart-reason-brg-mac')?.textContent, RESTART_NOT_SERVICE);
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
