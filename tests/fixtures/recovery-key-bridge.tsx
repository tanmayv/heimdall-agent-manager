// Browser fixture for REQ-RKB-3/4 visual evidence (tests/e2e/recovery_key_bridge_browser_check.mjs).
// The real device vault boots against an in-page FakeHub (genuine signed directory, no
// recovery key yet), so the shell, notices and gates read verified state. `?view=`:
//   shell     the authenticated AppShell (#/home for the notices, #/device/add for approval)
//   install   LocalBridgeFlow install step on a machine without a bridge
//   identity  LocalBridgeFlow identity step reviewing this machine's bridge request
//   settings  Settings > This machine without a bridge
// window.rkbFixture: bridgeCode / browserCode (pairing codes /device/add can look up),
// addPendingBrowser(), addRecoveryKey().
import React from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import AppShell from '../../src/ui/components/shell/AppShell';
import { ShortcutProvider } from '../../src/ui/services/shortcuts/ShortcutContext';
import { store } from '../../src/ui/store/store';
import * as dv from '../../src/ui/services/deviceVault';
import { memoryDeviceStore } from '../../src/ui/utils/deviceIdentity';
import { buildRecoveryKey } from '../../src/ui/utils/vaultRecovery';
import { parseStatement } from '../../src/ui/utils/vaultDirectoryVerify';
import { buildPairedRegistration } from '../../src/ui/utils/vaultDeviceFlows';
import { derivePairKeys, generatePairCode, generatePairSalt, pairBridgePayload, pairKeyMac, type PairKeys } from '../../src/ui/utils/vaultPairing';
import { pairingHubOrigin } from '../../src/ui/api/endpoints/vaultDevices';
import { toLowerHex } from '../../src/ui/utils/vaultStatements';
import { IdentityStep, MachineSteps } from '../../src/ui/components/bridge/LocalBridgeFlow';
import ThisMachineCard from '../../src/ui/components/settings/ThisMachineCard';
import { useBridgeIdentityRef, useBridgeIdentityState } from '../../src/ui/bridge/useBridgeIdentityState';
import { FakeHub, USER, browserPairCtx, hubApi, newBrowser } from '../helpers/vaultDirectoryFixture';
import '../../src/ui/styles.css';

const view = new URLSearchParams(location.search).get('view') || 'shell';
const origin = pairingHubOrigin();
const respond = (data: unknown, status = 200) => new Response(JSON.stringify(data), { status, headers: { 'content-type': 'application/json' } });

// ── the vault: this browser is the account's root device, no recovery key ──
const kv = memoryDeviceStore();
const root = await newBrowser(USER, kv);
const hub = new FakeHub();
await hub.genesis(root);
dv.configureDeviceVault({ kv, bridges: null, pollIntervalMs: 1e9, api: hubApi(hub) });
await dv.bootDeviceVault(USER, store.dispatch);

// ── pairing requests /device/add can look up ──
async function hexKey(alg: EcKeyGenParams, usages: KeyUsage[]): Promise<string> {
  const pair = await crypto.subtle.generateKey(alg, true, usages) as CryptoKeyPair;
  return toLowerHex(new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey)));
}
const bridgeCode = generatePairCode();
const bridgeSalt = generatePairSalt();
const bridgeKeys: PairKeys = await derivePairKeys(bridgeCode, { kind: 'bridge', userId: '', hubOrigin: origin, pairSalt: bridgeSalt });
const identityPub = await hexKey({ name: 'ECDSA', namedCurve: 'P-256' }, ['sign', 'verify']);
const bridgePub = await hexKey({ name: 'ECDH', namedCurve: 'P-256' }, ['deriveBits']);
const challenge = 'rkb-fixture-challenge-0123456789';
const bridgeInfo = {
  kind: 'bridge', is_bridge_enrollment: true, device_label: 'build-box', host_asserted: { device_label: 'build-box' },
  bridge_identity_public_key: identityPub, bridge_public_key: bridgePub, hub_observed: { bridge_public_key_on_record: bridgePub },
  code_challenge: challenge, pair_key_mac: await pairKeyMac(bridgeKeys, 'bridge', pairBridgePayload(identityPub, bridgePub, challenge)),
  pair_salt: bridgeSalt, pair_hub_origin: origin, reusable_bridges: [],
};
const browserCode = generatePairCode();
const browserSalt = generatePairSalt();
{
  const keys = await derivePairKeys(browserCode, { ...browserPairCtx(browserSalt), hubOrigin: origin });
  const reg = await buildPairedRegistration(await newBrowser(), 'Phone', keys);
  await hub.register(reg.statement, reg.pairLookup, reg.pairKeyMac, browserSalt, origin);
}

const originalFetch = window.fetch;
window.fetch = async (input, init) => {
  const url = new URL(input instanceof Request ? input.url : String(input), location.href);
  if (!url.pathname.startsWith('/api/v1/')) return originalFetch(input, init);
  const pathname = url.pathname.slice('/api/v1'.length);
  const body = init?.body ? JSON.parse(String(init.body)) : {};
  if (pathname === '/me') return respond({ data: { user_id: USER, display_name: 'Fixture Owner' } });
  if (pathname === '/device/pair-salts') {
    return respond({ data: { pairing_hub_origins: [], candidates: [
      { kind: 'bridge', pair_salt: bridgeSalt, pair_hub_origin: origin },
      { kind: 'browser', pair_salt: browserSalt, pair_hub_origin: origin },
    ] } });
  }
  if (pathname === '/device/verify') {
    for (const lookup of body.pair_lookups ?? []) {
      if (lookup === bridgeKeys.lookup) return respond({ data: bridgeInfo });
      if (hub.registered.has(lookup)) return respond({ data: hub.codeInfo(lookup) });
    }
    return respond({ error: { code: 'not_found', message: 'invalid or expired code' } }, 404);
  }
  if (pathname === '/bridges') return respond({ data: { bridges: [] } });
  if (pathname === '/attention') return respond({ data: { counts: { total: 0 }, items: [] } });
  if (pathname === '/settings/experiments') return respond({ data: { flags: [] } });
  return respond({ data: [] });
};

// ── a desktop app on a machine with no bridge yet ──
const manager: any = {
  getConfig: async () => ({ ok: true, supported: true, platform: 'linux', hubUrl: location.origin, defaultHubUrl: location.origin, bundledVersion: '' }),
  setHubUrl: async () => ({ ok: true }),
  getStatus: async () => ({ hub: location.origin, profile: '', supported: true, installed: false, enrolled: false, busy: false, operation: '', state: 'absent', bridge_id: '', error: '' }),
  list: async () => ({ ok: true, profiles: [] }),
  run: async () => ({ ok: true }),
  cancel: async () => ({ ok: true }),
  openLog: async () => ({ ok: true }),
  onEvent: () => () => {},
};

function Identity() {
  // Seed the per-run review with this machine's looked-up bridge request.
  useBridgeIdentityState('code', bridgeCode);
  useBridgeIdentityRef('lookupStarted', bridgeCode);
  useBridgeIdentityState('review', { info: bridgeInfo, keys: bridgeKeys, browser: null, fingerprint: 'B7Q2-M4XK-9F3P-TT6D', label: 'build-box', hubOrigin: origin, foreignOrigin: false });
  return <IdentityStep onDone={() => {}} onBack={() => {}} />;
}

function Panel({ children }: { children: React.ReactNode }) {
  return <main data-debug-id="rkb-fixture-panel" className="min-h-screen bg-canvas p-4 sm:p-8"><div className="mx-auto flex max-w-3xl flex-col gap-6">{children}</div></main>;
}

const content = view === 'install' ? <Panel><MachineSteps manager={manager} step="install" onStep={() => {}} onConnected={() => {}} /></Panel>
  : view === 'identity' ? <Panel><Identity /></Panel>
  : view === 'settings' ? <Panel><ThisMachineCard manager={manager} /></Panel>
  : <ShortcutProvider><AppShell /></ShortcutProvider>;

Object.assign(window, {
  rkbFixture: {
    bridgeCode,
    browserCode,
    /** Another browser asks to join (the pending-devices notice). */
    async addPendingBrowser() {
      const salt = generatePairSalt();
      const keys = await derivePairKeys(generatePairCode(), { ...browserPairCtx(salt), hubOrigin: origin });
      const reg = await buildPairedRegistration(await newBrowser(), 'Tablet', keys);
      await hub.register(reg.statement, reg.pairLookup, reg.pairKeyMac, salt, origin);
      await dv.fetchVerifiedChain();
    },
    /** Approve a recovery key the way Settings does, then refetch the directory. */
    async addRecoveryKey() {
      const bytes = await hub.keyringBytes(root);
      const { body, deviceId } = await buildRecoveryKey(root, await hub.chain(), bytes, crypto.getRandomValues(new Uint8Array(16)));
      bytes.fill(0);
      await hub.append(body.statement, body.signature);
      const st = parseStatement(body.statement)!;
      hub.rows.set(deviceId, {
        device_id: deviceId, kind: 'recovery', label: 'Recovery key', status: 'approved', sign_alg: st.subject_sign_alg, wrap_alg: st.subject_wrap_alg,
        sign_public_key: st.subject_sign_pub, ecdh_public_key: st.subject_ecdh_pub, approved_by_device_id: root.deviceId,
      } as any);
      hub.wraps.set(deviceId, body.wrap);
      await dv.fetchVerifiedChain();
    },
    state: () => store.getState().deviceVault,
  },
});
createRoot(document.getElementById('root')!).render(<Provider store={store}>{content}</Provider>);
