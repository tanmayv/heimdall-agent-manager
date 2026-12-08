// Bridge Settings update section: one Version card across re-renders, live progress
// while an update runs (bridge list polling), and "Update now" (force) before
// starting and while the update waits for busy agents.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_bridge_update_live_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';

// Dynamic imports run after the harness registers its Vite-style module resolver.
const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
const { default: BridgesPanel } = await import('../src/ui/components/settings/BridgesPanel.tsx');
const { BRIDGE_UPDATE_POLL_MS } = await import('../src/ui/components/settings/BridgeUpdateSection.tsx');

const ID = 'bridge-live';
const choices = [{ version: 'v0.5.70', prerelease: false, downgrade: false, artifact_available: true }];
const baseBridge = {
  bridge_id: ID, label: 'Live bridge', status: 'online', runtime_connected: true,
  version: '0.5.67', latest_version: '0.5.70', update_available: true, update_choices: choices,
  update_status: 'idle', active_instance_count: 2,
};

/** Renders BridgesPanel against a fake Hub whose bridge row the test drives. */
async function mountPanel() {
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
  const hub = { bridge: { ...baseBridge } as Record<string, any>, listCalls: 0, updates: [] as any[],
    onUpdate: (_body: any) => {} };
  const previousFetch = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const path = new URL(String(input), 'https://hub.example.test').pathname;
    if (path.endsWith('/update') && init.method === 'POST') {
      const body = JSON.parse(init.body);
      hub.updates.push(body);
      hub.onUpdate(body);
      return Response.json({ data: { status: 'dispatched' } });
    }
    if (path === '/api/v1/bridges') { hub.listCalls += 1; return Response.json({ data: [{ ...hub.bridge }] }); }
    if (path.endsWith('/provider-status')) return Response.json({ data: { providers: [], extension_commands: [] } });
    if (path.includes('pending')) return Response.json({ data: [] });
    if (path.includes('telemetry')) return Response.json({ data: { enabled: false } });
    if (path.includes('/events')) return Response.json({ data: { events: [] } });
    if (path.endsWith('/auto-update')) return Response.json({ data: { enabled: true } });
    throw new Error(`Unexpected request: ${init.method || 'GET'} ${path}`);
  }) as typeof fetch;
  const root = createRoot(dom.window.document.getElementById('root')!);
  const doc = dom.window.document;
  const query = (id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  const click = async (id: string) => { const node = query(id); assert.ok(node, id); await act(async () => node.click()); };
  /** "sections/ids": Version sections on the page and elements carrying this bridge's update id. */
  const versionCards = () => `${doc.querySelectorAll('section[aria-label="Version"]').length}/${doc.querySelectorAll(`[data-debug-id="settings-bridge-update-${ID}"]`).length}`;
  const text = () => query(`settings-bridge-update-${ID}`)?.textContent || '';
  /** Lets RTK Query polls and refetches land until `ready()` or the deadline. */
  const waitFor = async (ready: () => boolean, label: string, ms = BRIDGE_UPDATE_POLL_MS * 3) => {
    const deadline = Date.now() + ms;
    while (!ready()) {
      assert.ok(Date.now() < deadline, `timed out waiting for: ${label}`);
      await act(async () => { await new Promise((resolve) => setTimeout(resolve, 50)); });
    }
  };
  /** Pushes a new bridge row to the panel the way a Hub bridge event does. */
  const refresh = async (patch: Record<string, any>) => {
    Object.assign(hub.bridge, patch);
    const calls = hub.listCalls;
    await act(async () => { store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Bridges', id: 'LIST' }])); });
    await waitFor(() => hub.listCalls > calls, 'refetch');
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)); });
  };
  await act(async () => root.render(React.createElement(Provider, { store, children: React.createElement(BridgesPanel) })));
  await click(`settings-bridge-card-${ID}`);
  const cleanup = async () => {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    globalThis.fetch = previousFetch;
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete (globalThis as any)[key];
    }
  };
  return { hub, query, click, versionCards, text, waitFor, refresh, cleanup };
}

test('the bridge page shows exactly one Version card while the bridge row changes', async () => {
  const ui = await mountPanel();
  try {
    assert.equal(ui.versionCards(), '1/1');
    for (const patch of [{ update_status: 'updating' }, { update_status: 'draining', update_message: 'Waiting for active agent tasks to finish...' },
      { update_status: 'downloading', update_progress: 20, update_message: '' }, { update_status: 'idle', version: '0.5.70', update_available: false }]) {
      await ui.refresh(patch);
      assert.equal(ui.versionCards(), '1/1', `one Version card after ${JSON.stringify(patch)}`);
    }
  } finally {
    await ui.cleanup();
  }
});

test('after Update the section follows progress to Update completed without reopening, then stops polling', async () => {
  const ui = await mountPanel();
  const stages = [
    { update_status: 'draining', update_message: 'Waiting for active agent tasks to finish...' },
    { update_status: 'downloading', update_progress: 20, update_message: 'Downloading update tarball...' },
    { update_status: 'idle', update_message: '', update_progress: 0, version: '0.5.70', update_available: false, active_instance_count: 0 },
  ];
  try {
    // The Hub stamps "updating" when it dispatches; each later list read moves one stage on.
    ui.hub.onUpdate = () => { Object.assign(ui.hub.bridge, { update_status: 'updating' }); };
    await ui.click(`settings-bridge-update-btn-${ID}`);
    assert.deepEqual(ui.hub.updates[0], { target_version: 'v0.5.70', force: false, allow_downgrade: false, update_extensions: true, drain_timeout_seconds: 60 });
    await ui.waitFor(() => /Starting update|Updating/.test(ui.text()), 'running after Update');
    for (const stage of stages) {
      Object.assign(ui.hub.bridge, stage);
      const pattern = stage.update_status === 'idle' ? /Update completed/ : new RegExp(stage.update_message.replace(/\./g, '\\.'));
      await ui.waitFor(() => pattern.test(ui.text()), `section shows ${stage.update_status}`);
    }
    assert.equal(ui.versionCards(), '1/1');
    const calls = ui.hub.listCalls;
    await new Promise((resolve) => setTimeout(resolve, BRIDGE_UPDATE_POLL_MS + 500));
    assert.equal(ui.hub.listCalls, calls, 'no bridge list polling once the update is done');
  } finally {
    await ui.cleanup();
  }
});

test('Update now before starting sends a forced update; it is offered only while agents are busy', async () => {
  const ui = await mountPanel();
  try {
    assert.match(ui.text(), /2 agents are working\. Update lets them finish their turn; Update now stops them mid-turn\./);
    await ui.click(`settings-bridge-update-${ID}-force`);
    assert.deepEqual(ui.hub.updates[0], { target_version: 'v0.5.70', force: true, allow_downgrade: false, update_extensions: true, drain_timeout_seconds: 0 });
  } finally {
    await ui.cleanup();
  }
  const quiet = await mountPanel();
  try {
    await quiet.refresh({ active_instance_count: 0 });
    assert.ok(quiet.query(`settings-bridge-update-btn-${ID}`));
    assert.equal(quiet.query(`settings-bridge-update-${ID}-force`), null, 'no Update now without busy agents');
  } finally {
    await quiet.cleanup();
  }
});

test('Update now while the update waits for busy agents sends a forced request for the same target', async () => {
  const ui = await mountPanel();
  try {
    ui.hub.onUpdate = () => { Object.assign(ui.hub.bridge, { update_status: 'draining', update_message: 'Waiting for active agent tasks to finish...' }); };
    await ui.click(`settings-bridge-update-btn-${ID}`);
    await ui.waitFor(() => /Waiting for active agent tasks/.test(ui.text()), 'draining');
    assert.match(ui.text(), /Update now stops the agents mid-turn\./);
    ui.hub.onUpdate = () => { Object.assign(ui.hub.bridge, { update_status: 'downloading', update_message: 'Downloading update tarball...' }); };
    await ui.click(`settings-bridge-update-${ID}-force`);
    assert.deepEqual(ui.hub.updates.map((body) => body.force), [false, true]);
    assert.deepEqual(ui.hub.updates[1], { target_version: 'v0.5.70', force: true, allow_downgrade: false, update_extensions: true, drain_timeout_seconds: 0 });
    await ui.waitFor(() => /Downloading update tarball/.test(ui.text()), 'downloading after Update now');
    assert.equal(ui.query(`settings-bridge-update-${ID}-force`), null, 'Update now only while the update waits for agents');
    assert.equal(ui.versionCards(), '1/1');
  } finally {
    await ui.cleanup();
  }
});

test('Update now is offered on a page opened while an update already waits for agents', async () => {
  const ui = await mountPanel();
  try {
    await ui.refresh({ update_status: 'draining', update_message: 'Waiting for active agent tasks to finish...' });
    await ui.click(`settings-bridge-update-${ID}-force`);
    assert.deepEqual(ui.hub.updates, [{ target_version: 'v0.5.70', force: true, allow_downgrade: false, update_extensions: true, drain_timeout_seconds: 0 }]);
  } finally {
    await ui.cleanup();
  }
});
