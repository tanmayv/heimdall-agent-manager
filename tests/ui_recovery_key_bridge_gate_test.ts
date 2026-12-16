// REQ-RKB-2..5: a recovery key before bridges.
//  - The verified vault state says whether the account has an approved recovery key
//    (publishChain fills hasRecoveryKey from the verified directory).
//  - Adding a bridge (/device/add, the desktop/settings install and identity steps,
//    re-enroll) is blocked with a warning linking to /settings/devices until it does;
//    approving a browser never is. The hub's `recovery_key_required` refusal reads cleanly.
//  - A dismissable bottom-right notice asks for a recovery key, stacks with the
//    pending-devices notice, opens the create flow in /settings/devices on click
//    (FTF W04), is dismissed per account,
//    and goes away once a recovery key exists.
// Hermetic: jsdom, a fake hub for the verified directory, a stubbed fetch.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_recovery_key_bridge_gate_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { REPO_ROOT } from './helpers/vaultEndpointHarness.ts';
import { FakeHub, USER, hubApi, newBrowser } from './helpers/vaultDirectoryFixture.ts';

const slice = await import('../src/ui/store/deviceVaultSlice.ts');
const deviceVaultReducer = slice.default;
const { initialDeviceVaultState, deviceVaultDirectoryVerified, deviceVaultSignedOut, deviceVaultStatusChanged } = slice;
const dv = await import('../src/ui/services/deviceVault.ts');
const ident = await import('../src/ui/utils/deviceIdentity.ts');
const { buildRecoveryKey } = await import('../src/ui/utils/vaultRecovery.ts');
const { parseStatement } = await import('../src/ui/utils/vaultDirectoryVerify.ts');
const { ApiError } = await import('../src/ui/api/cookieFetch.ts');
const gate = await import('../src/ui/components/devices/RecoveryKeyRequired.tsx');
const { errText: approvalErrText } = await import('../src/ui/components/devices/DeviceApprovalPage.tsx');
const { RecoveryKeyNotice, RECOVERY_KEY_NOTICE_DISMISSED_KEY } = await import('../src/ui/components/devices/RecoveryKeyNotice.tsx');
const { VaultNotices } = await import('../src/ui/components/devices/VaultNotices.tsx');
const { IdentityStep } = await import('../src/ui/components/bridge/LocalBridgeFlow.tsx');
const { useBridgeIdentityState, useBridgeIdentityRef } = await import('../src/ui/bridge/useBridgeIdentityState.ts');
const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');

const CREATE_RECOVERY_KEY = '#/settings/devices?recovery=create';
const READY = { ...initialDeviceVaultState, status: 'ready' as const, userId: USER, accountFingerprint: 'AAAA-BBBB' };

function source(rel: string): string {
  return fs.readFileSync(path.join(REPO_ROOT, rel), 'utf8');
}

/** A jsdom window with React's act environment and a fresh localStorage. */
function withDom() {
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.example.test/' });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({
    window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node,
    localStorage: dom.window.localStorage, IS_REACT_ACT_ENVIRONMENT: true,
  })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  const root = createRoot(dom.window.document.getElementById('root')!);
  const find = (id: string) => dom.window.document.querySelector<HTMLElement>(`[data-debug-id="${id}"]`);
  const restore = () => {
    act(() => root.unmount());
    dom.window.close();
    for (const [key, desc] of saved) {
      if (desc) Object.defineProperty(globalThis, key, desc);
      else delete (globalThis as any)[key];
    }
  };
  return { dom, root, find, restore };
}

// ── REQ-RKB-2: verified vault state ─────────────────────────────────────────

test('deviceVaultSlice: hasRecoveryKey defaults to false, follows the verified directory and resets on sign-out', () => {
  assert.equal(initialDeviceVaultState.hasRecoveryKey, false);
  const verified = (hasRecoveryKey: boolean) => deviceVaultDirectoryVerified({
    accountFingerprint: 'AAAA', currentEpoch: 1, directoryVersion: 2, headHash: 'abc', staleHead: false, reset: null, pendingDevices: [], hasRecoveryKey,
  });
  let s = deviceVaultReducer(undefined, verified(true));
  assert.equal(s.hasRecoveryKey, true);
  s = deviceVaultReducer(s, deviceVaultStatusChanged({ status: 'ready' }));
  assert.equal(s.hasRecoveryKey, true, 'a status change keeps the verified answer');
  assert.equal(deviceVaultReducer(s, verified(false)).hasRecoveryKey, false, 'a revoked recovery key turns it off again');
  assert.equal(deviceVaultReducer(s, deviceVaultSignedOut()).hasRecoveryKey, false);
});

test('publishChain: hasRecoveryKey comes from the verified directory and turns on once a recovery key is approved', async () => {
  const kv = ident.memoryDeviceStore();
  const root = await newBrowser(USER, kv);
  const hub = new FakeHub();
  await hub.genesis(root);
  dv.configureDeviceVault({ kv, bridges: null, pollIntervalMs: 1e9, api: hubApi(hub) });
  const store = configureStore({ reducer: { deviceVault: deviceVaultReducer } });
  dv.stopDeviceVault();
  try {
    await dv.bootDeviceVault(USER, store.dispatch as any);
    assert.equal(store.getState().deviceVault.status, 'ready');
    assert.equal(store.getState().deviceVault.hasRecoveryKey, false, 'genesis alone has no recovery key');
    // Approve a recovery key exactly as Settings does (production builder), then refetch.
    const bytes = await hub.keyringBytes(root);
    const { body, deviceId } = await buildRecoveryKey(root, await hub.chain(), bytes, new Uint8Array(16).fill(7));
    bytes.fill(0);
    // What POST /vault/recovery-key stores: the log op, the approved row and its wrap.
    await hub.append(body.statement, body.signature);
    const st = parseStatement(body.statement)!;
    hub.rows.set(deviceId, {
      device_id: deviceId, kind: 'recovery', label: 'Recovery key', status: 'approved', sign_alg: st.subject_sign_alg, wrap_alg: st.subject_wrap_alg,
      sign_public_key: st.subject_sign_pub, ecdh_public_key: st.subject_ecdh_pub, approved_by_device_id: root.deviceId,
    } as any);
    hub.wraps.set(deviceId, body.wrap);
    await dv.fetchVerifiedChain();
    assert.equal(store.getState().deviceVault.hasRecoveryKey, true);
  } finally {
    dv.stopDeviceVault();
  }
});

// ── REQ-RKB-3: bridge-add gating ────────────────────────────────────────────

test('bridgeAddBlocked: a bridge waits for a recovery key, a browser never does', () => {
  assert.equal(gate.bridgeAddBlocked(false), true);
  assert.equal(gate.bridgeAddBlocked(false, false), true);
  assert.equal(gate.bridgeAddBlocked(false, true), false, 'approving a browser is never blocked');
  assert.equal(gate.bridgeAddBlocked(true), false);
  assert.equal(gate.bridgeAddBlocked(true, true), false);
});

test('the hub refusal recovery_key_required reads as the recovery-key message on both approval surfaces', () => {
  const refused = new ApiError('a recovery key is required before adding a bridge', 400, 'validation_failed', undefined, undefined, { reason: 'recovery_key_required' });
  assert.equal(gate.isRecoveryKeyRequiredError(refused), true);
  assert.equal(gate.isRecoveryKeyRequiredError(new ApiError('other', 400, 'validation_failed', undefined, undefined, { reason: 'device_exists' })), false);
  assert.equal(gate.isRecoveryKeyRequiredError(new Error('recovery_key_required')), false);
  assert.equal(approvalErrText(refused), gate.RECOVERY_KEY_REQUIRED_MESSAGE);
  assert.match(gate.RECOVERY_KEY_REQUIRED_MESSAGE, /recovery key/);
});

test('RecoveryKeyRequiredAlert: a warning that links to the create flow in /settings/devices', () => {
  const { root, find, restore } = withDom();
  try {
    act(() => root.render(React.createElement(gate.RecoveryKeyRequiredAlert, { debugId: 'x-recovery' })));
    const alert = find('x-recovery')!;
    assert.ok(alert);
    assert.equal(alert.getAttribute('role'), 'status');
    assert.match(alert.textContent!, /Set up a recovery key first/);
    assert.equal(find('x-recovery-link')!.getAttribute('href'), CREATE_RECOVERY_KEY);
  } finally {
    restore();
  }
});

test('LocalBridgeFlow IdentityStep: Approve is disabled with the warning until a recovery key exists', async () => {
  const { root, find, restore } = withDom();
  const originalFetch = globalThis.fetch;
  globalThis.fetch = (async () => new Response(JSON.stringify({ data: { bridges: [] } }), { status: 200, headers: { 'Content-Type': 'application/json' } })) as typeof fetch;
  const review = {
    info: { kind: 'bridge', device_label: 'Laptop', host_asserted: {}, reusable_bridges: [] },
    keys: {}, browser: null, fingerprint: 'ABCD-EFGH', label: 'Laptop', hubOrigin: 'https://hub.example.test:443', foreignOrigin: false,
  };
  // The identity review lives in a per-run store; seed a looked-up bridge request.
  function Seeded() {
    useBridgeIdentityState('code', 'CODE-SEEDED');
    useBridgeIdentityRef('lookupStarted', 'CODE-SEEDED');
    useBridgeIdentityState('review', review);
    return React.createElement(IdentityStep, { onDone: () => {}, onBack: () => {} });
  }
  const store = configureStore({
    reducer: { deviceVault: deviceVaultReducer, [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (g) => g({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware),
    preloadedState: { deviceVault: { ...READY, userId: '' } } as any,
  });
  const settle = () => act(async () => { await new Promise((r) => setTimeout(r, 0)); });
  const approve = () => find('setup-identity-approve-btn') as HTMLButtonElement;
  try {
    await act(async () => root.render(React.createElement(Provider, { store }, React.createElement(Seeded))));
    await settle();
    assert.ok(approve(), 'the review renders');
    assert.equal(approve().disabled, true);
    assert.ok(find('setup-identity-recovery-key-required'));
    assert.equal(find('setup-identity-recovery-key-required-link')!.getAttribute('href'), CREATE_RECOVERY_KEY);
    await act(async () => { store.dispatch(deviceVaultDirectoryVerified({ accountFingerprint: 'AAAA', currentEpoch: 1, directoryVersion: 3, headHash: 'h', staleHead: false, reset: null, pendingDevices: [], hasRecoveryKey: true })); });
    await settle();
    assert.equal(find('setup-identity-recovery-key-required'), null, 'the warning goes once a recovery key exists');
    assert.equal(approve().disabled, false);
  } finally {
    globalThis.fetch = originalFetch;
    store.dispatch(heimdallApi.util.resetApiState());
    restore();
  }
});

test('every bridge-add surface is wired to the recovery-key gate; browser approvals are not', () => {
  const approval = source('src/ui/components/devices/DeviceApprovalPage.tsx');
  assert.match(approval, /needsRecoveryKey = phase\.kind === 'review' && bridgeAddBlocked\(hasRecoveryKey, Boolean\(phase\.browser\)\)/);
  assert.match(approval, /data-debug-id="device-approval-approve-btn" variant="primary" disabled=\{needsRecoveryKey \|\|/);
  assert.match(approval, /if \(phase\.kind !== 'review' \|\| needsRecoveryKey\) return;/);
  assert.match(approval, /RecoveryKeyRequiredAlert debugId="device-approval-recovery-key-required"/);
  assert.doesNotMatch(approval, /device-approval-deny-btn"[^>]*needsRecoveryKey/, 'Deny stays enabled');

  const flow = source('src/ui/components/bridge/LocalBridgeFlow.tsx');
  assert.match(flow, /RecoveryKeyRequiredAlert debugId="setup-install-recovery-key-required"/);
  assert.match(flow, /data-debug-id="setup-install-btn" leading=\{<Icon name="download" size="sm" \/>\} disabled=\{!hasRecoveryKey \|\|/);
  assert.match(flow, /if \(kind === 'setup'\) \{\n\s+if \(!hasRecoveryKey\) return;/);

  const card = source('src/ui/components/settings/ThisMachineCard.tsx');
  assert.match(card, /settings-this-machine-setup-btn" disabled=\{busy \|\| !hasRecoveryKey\}/);
  assert.match(card, /settings-this-machine-reenroll-btn" disabled=\{busy \|\| !hasRecoveryKey\}/);
  assert.match(card, /if \(kind === 'reenroll' && !hasRecoveryKey\) return;/);
  assert.match(card, /RecoveryKeyRequiredAlert debugId="settings-this-machine-recovery-key-required"/);
});

// ── REQ-RKB-4: dismissable notice ───────────────────────────────────────────

function noticeStore(state: any) {
  return configureStore({ reducer: { deviceVault: deviceVaultReducer }, preloadedState: { deviceVault: state } });
}

test('RecoveryKeyNotice: shows only when ready without a recovery key, and goes away as soon as one exists', () => {
  const { root, find, restore } = withDom();
  try {
    for (const status of ['initializing', 'pending-approval', 'error'] as const) {
      act(() => root.render(React.createElement(Provider, { store: noticeStore({ ...READY, status }) }, React.createElement(RecoveryKeyNotice))));
      assert.equal(find('vault-recovery-key-notice'), null, status);
    }
    const store = noticeStore(READY);
    act(() => root.render(React.createElement(Provider, { store }, React.createElement(RecoveryKeyNotice))));
    const notice = find('vault-recovery-key-notice')!;
    assert.ok(notice);
    assert.match(notice.textContent!, /Set up a recovery key/);
    assert.equal(find('vault-recovery-key-notice-link')!.getAttribute('href'), CREATE_RECOVERY_KEY);
    assert.ok(find('vault-recovery-key-notice-dismiss')!.querySelector('svg'), 'the close control is an icon');
    act(() => { store.dispatch(deviceVaultDirectoryVerified({ accountFingerprint: 'AAAA-BBBB', currentEpoch: 1, directoryVersion: 2, headHash: 'h', staleHead: false, reset: null, pendingDevices: [], hasRecoveryKey: true })); });
    assert.equal(find('vault-recovery-key-notice'), null);
  } finally {
    restore();
  }
});

test('RecoveryKeyNotice: clicking the card opens /settings/devices; dismissing does not navigate', () => {
  const { dom, root, find, restore } = withDom();
  try {
    act(() => root.render(React.createElement(Provider, { store: noticeStore(READY) }, React.createElement(RecoveryKeyNotice))));
    assert.equal(find('vault-recovery-key-notice-link')!.getAttribute('href'), CREATE_RECOVERY_KEY, '"Set up now" opens the create flow');
    act(() => find('vault-recovery-key-notice')!.click());
    assert.equal(dom.window.location.hash, CREATE_RECOVERY_KEY);
    dom.window.location.hash = '#/home';
    act(() => find('vault-recovery-key-notice-dismiss')!.click());
    assert.equal(dom.window.location.hash, '#/home', 'dismiss never navigates');
    assert.equal(find('vault-recovery-key-notice'), null);
  } finally {
    restore();
  }
});

test('RecoveryKeyNotice: a dismissal is remembered for this account only', () => {
  const { root, find, restore } = withDom();
  try {
    act(() => root.render(React.createElement(Provider, { store: noticeStore(READY) }, React.createElement(RecoveryKeyNotice))));
    act(() => find('vault-recovery-key-notice-dismiss')!.click());
    assert.equal(localStorage.getItem(RECOVERY_KEY_NOTICE_DISMISSED_KEY), READY.accountFingerprint);
    // A fresh mount (reload) of the same account stays dismissed.
    act(() => root.unmount());
    const again = createRoot(document.getElementById('root')!);
    act(() => again.render(React.createElement(Provider, { store: noticeStore(READY) }, React.createElement(RecoveryKeyNotice))));
    assert.equal(find('vault-recovery-key-notice'), null);
    // Another account still sees it.
    act(() => again.render(React.createElement(Provider, { store: noticeStore({ ...READY, userId: 'usr_other', accountFingerprint: 'CCCC-DDDD' }) }, React.createElement(RecoveryKeyNotice))));
    assert.ok(find('vault-recovery-key-notice'));
    act(() => again.unmount());
  } finally {
    // root was already unmounted above; restore() unmounts again harmlessly.
    restore();
  }
});

test('VaultNotices: the recovery-key and pending-devices notices stack in one fixed column bottom-right, clear of the sidebar', () => {
  const { root, find, restore } = withDom();
  try {
    const state = { ...READY, pendingDevices: [{ deviceId: 'dev_new', kind: 'browser', fingerprint: 'F' }] };
    act(() => root.render(React.createElement(Provider, { store: noticeStore(state) }, React.createElement(VaultNotices))));
    const stack = find('vault-notices')!;
    assert.match(stack.getAttribute('style') || '', /bottom: calc\(var\(--app-viewport-bottom-offset, 0px\) \+ var\(--ui-bottom-chrome, 32px\) \+ 12px\)/);
    assert.equal(stack.style.top, '', 'not pinned to the top (FTF W01: it covered the sidebar navigation)');
    assert.ok(!stack.classList.contains('left-2'), 'not on the sidebar side');
    for (const cls of ['fixed', 'right-2', 'flex', 'flex-col', 'gap-2', 'pointer-events-none']) assert.ok(stack.classList.contains(cls), cls);
    const pending = find('vault-pending-devices-banner')!;
    const recovery = find('vault-recovery-key-notice')!;
    assert.equal(pending.parentElement, stack);
    assert.equal(recovery.parentElement, stack);
    for (const card of [pending, recovery]) {
      assert.ok(!card.classList.contains('fixed'), 'cards are laid out by the stack, never positioned on their own');
      assert.ok(card.classList.contains('pointer-events-auto'));
    }
    assert.match(source('src/ui/components/shell/AppShell.tsx'), /<VaultNotices \/>/);
  } finally {
    restore();
  }
});
