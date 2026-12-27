// Settings → Devices built from a VERIFIED chain (utils/devicesPanelModel.ts +
// components/settings/DevicesPanel.tsx DevicesList; plan requirement 3). The current
// device never gets a revoke button; the revoke confirmation lists the devices the
// target approved (revocation does not cascade); the last approver cannot be revoked.
// Hermetic: fake hub built with the production builders.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_vault_devices_panel_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { FakeHub, newBrowser } from './helpers/vaultDirectoryFixture.ts';

const React = (await import('react')).default;
const { renderToStaticMarkup } = await import('react-dom/server');
const { DevicesList } = await import('../src/ui/components/settings/DevicesPanel.tsx');
const { buildDeviceRows, splitDeviceRows } = await import('../src/ui/utils/devicesPanelModel.ts');

/** Root A ("Laptop") approves B ("Phone"); B approves C ("Tablet") and a bridge. */
async function account() {
  const hub = new FakeHub();
  const a = await newBrowser();
  const b = await newBrowser();
  const c = await newBrowser();
  await hub.genesis(a, 'Laptop');
  await hub.addBrowser(a, b, 'Phone');
  await hub.addBrowser(b, c, 'Tablet');
  const bridge = await hub.addBridge(b, 'brg_1', 'build-box');
  return { hub, a, b, c, bridge, chain: await hub.chain() };
}

const html = (rows: any[], confirmRevokeId = '') => renderToStaticMarkup(React.createElement(DevicesList, { rows, confirmRevokeId }));

test('the current device is listed first, marked, and has no revoke button', async () => {
  const { a, b, c, chain } = await account();
  for (const me of [a, b, c]) {
    const rows = await buildDeviceRows(chain, me.deviceId);
    assert.equal(rows[0].deviceId, me.deviceId);
    assert.equal(rows[0].isCurrent, true);
    assert.equal(rows[0].canRevoke, false);
    const out = html(rows);
    assert.match(out, /settings-device-current-badge/);
    assert.doesNotMatch(out, new RegExp(`settings-device-revoke-btn-${me.deviceId}`), 'no revoke for this device');
    for (const other of rows.slice(1)) assert.match(out, new RegExp(`settings-device-revoke-btn-${other.deviceId}`));
  }
});

test('revoke confirmation lists the devices the target approved, from the signed log', async () => {
  const { a, b, chain } = await account();
  const rows = await buildDeviceRows(chain, a.deviceId);
  const rowB = rows.find((r) => r.deviceId === b.deviceId)!;
  assert.deepEqual([...rowB.approvedDeviceLabels].sort(), ['Tablet', 'build-box']);
  const out = html(rows, b.deviceId);
  assert.match(out, new RegExp(`settings-device-revoke-confirm-${b.deviceId}`));
  assert.match(out, new RegExp(`settings-device-revoke-approved-${b.deviceId}`));
  assert.match(out, /Tablet/);
  assert.match(out, /build-box/);
  assert.match(out, /does NOT revoke them/);
  // A device that approved nothing gets no such list.
  const rowC = rows.find((r) => r.label === 'Tablet')!;
  assert.deepEqual(rowC.approvedDeviceLabels, []);
  assert.doesNotMatch(html(rows, rowC.deviceId), /settings-device-revoke-approved-/);
});

test('the last approver cannot be revoked; a device the log revoked has no revoke action', async () => {
  const hub = new FakeHub();
  const a = await newBrowser();
  const b = await newBrowser();
  const c = await newBrowser();
  await hub.genesis(a, 'Laptop');
  await hub.addBrowser(a, b, 'Phone');
  await hub.addBrowser(a, c, 'Tablet');
  await hub.addBridge(a, 'brg_1', 'build-box');
  // A revokes B; C remains, so the last-approver guard allows it.
  await hub.revoke(a, b.deviceId);
  // Seen from C, revoking A would leave C as the only approver.
  const rows = await buildDeviceRows(await hub.chain(), c.deviceId);
  const rowA = rows.find((r) => r.deviceId === a.deviceId)!;
  assert.equal(rowA.canRevoke, false);
  assert.match(rowA.revokeBlockedReason, /Only other approver/);
  const rowB = rows.find((r) => r.deviceId === b.deviceId)!;
  assert.equal(rowB.status, 'revoked');
  assert.doesNotMatch(html(rows), new RegExp(`settings-device-revoke-btn-${b.deviceId}`));
});

test('bridges are split out of the device list and revoked rows are hidden', async () => {
  const { a, chain } = await account();
  const rows = await buildDeviceRows(chain, a.deviceId);
  const revoked = { ...rows.find((r) => r.kind !== 'bridge' && !r.isCurrent)!, deviceId: 'dev_revoked', status: 'revoked' as const };
  const revokedBridge = { ...rows.find((r) => r.kind === 'bridge')!, deviceId: 'dev_revoked_bridge', status: 'revoked' as const };
  const { bridges, devices } = splitDeviceRows([...rows, revoked, revokedBridge]);
  assert.ok(bridges.length > 0 && bridges.every((r) => r.kind === 'bridge' && r.status !== 'revoked'));
  assert.ok(devices.length > 0 && devices.every((r) => r.kind !== 'bridge' && r.status !== 'revoked'));
  assert.equal(devices[0].deviceId, a.deviceId, 'the current device stays first');
  assert.equal(bridges.length + devices.length, rows.filter((r) => r.status !== 'revoked').length);
  const emptyOut = renderToStaticMarkup(React.createElement(DevicesList, { rows: [], emptyText: 'No devices yet.' }));
  assert.match(emptyOut, /settings-devices-empty/);
  assert.match(emptyOut, /No devices yet\./);
});

test('a device list that fails to load or verify says so and never shows "Loading your devices…"', async () => {
  const { JSDOM } = await import('jsdom');
  const { act } = await import('react');
  const { createRoot } = await import('react-dom/client');
  const { Provider } = await import('react-redux');
  const { configureStore } = await import('@reduxjs/toolkit');
  const deviceVaultReducer = (await import('../src/ui/store/deviceVaultSlice.ts')).default;
  const dv = await import('../src/ui/services/deviceVault.ts');
  const { default: DevicesPanel } = await import('../src/ui/components/settings/DevicesPanel.tsx');
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.example.test/#/settings/devices' });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({
    window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node,
    localStorage: dom.window.localStorage, IS_REACT_ACT_ENVIRONMENT: true,
  })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  const consoleError = console.error;
  console.error = () => {};
  // No device vault is running, so fetchVerifiedChain throws: the same path as a directory that does not verify.
  dv.stopDeviceVault();
  const root = createRoot(dom.window.document.getElementById('root')!);
  try {
    const store = configureStore({ reducer: { deviceVault: deviceVaultReducer } });
    await act(async () => root.render(React.createElement(Provider, { store }, React.createElement(DevicesPanel))));
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
    const doc = dom.window.document;
    assert.match(doc.querySelector('[data-debug-id="settings-devices-load-error"]')?.textContent || '', /Could not verify your device list/);
    assert.doesNotMatch(doc.body.textContent || '', /Loading your devices/);
    assert.equal(doc.querySelector('[data-debug-id="settings-devices-empty"]'), null);
  } finally {
    act(() => root.unmount());
    console.error = consoleError;
    dom.window.close();
    for (const [key, desc] of saved) {
      if (desc) Object.defineProperty(globalThis, key, desc);
      else delete (globalThis as any)[key];
    }
  }
});
