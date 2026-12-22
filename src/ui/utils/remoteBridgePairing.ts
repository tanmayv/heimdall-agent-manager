// Hub-blind pairing of a REMOTE (cloud) bridge from the browser (C11.5, P-cloud3 §4.1).
//
// Unlike a local bridge, a remote bridge has no terminal to print a code, so THIS
// browser draws the pairing code S and pair_salt:
//
//   1. drawRemoteBridgePairing: draw S + pair_salt, derive the pairing keys. S is
//      handed only to the cloud Worker (C2/C6: a pinned origin, never a hub URL) and
//      never to any hub endpoint; the hub only ever sees the derived lookup.
//   2. the Worker starts the container with S; the bridge enrolls (/device/authorize)
//      with key_mac over identity | ECDH | wrap key | PKCE challenge;
//   3. approveRemoteBridge: resolve the grant by lookup, verify key_mac BEFORE anything
//      is signed or sealed (a key the hub substituted fails here), approve with a
//      standing keyring wrap sealed to the verified wrap key, wait for the bridge to
//      connect, and deliver the keyring with the pair_mac it checks on its first pin.
//
// Every effect goes through `deps`, so the ordering above is testable without a hub.

import { checkRemoteBridgeCodeInfo, buildRemoteBridgeApproval, FlowRefused } from './vaultDeviceFlows.ts';
import { derivePairKeys, generatePairCode, generatePairSalt, isPairHubOrigin, pairApproveMac, type PairKeys } from './vaultPairing.ts';
import type { DeviceIdentity } from './deviceIdentity.ts';
import type { VerifiedChain } from './vaultDirectoryVerify.ts';
import type { BridgeApprovalBody, BridgeCodeInfo, DeviceCodeInfo } from '../api/endpoints/vaultDevices.ts';

/** A pairing this browser started. `code` is secret: give it to the Worker only. */
export interface RemoteBridgePairing {
  code: string;
  pairSalt: string;
  hubOrigin: string;
  keys: PairKeys;
}

export async function drawRemoteBridgePairing(hubOrigin: string): Promise<RemoteBridgePairing> {
  if (!isPairHubOrigin(hubOrigin)) throw new Error('Invalid hub origin for pairing');
  const code = generatePairCode();
  const pairSalt = generatePairSalt();
  const keys = await derivePairKeys(code, { kind: 'remote_bridge', userId: '', hubOrigin, pairSalt });
  return { code, pairSalt, hubOrigin, keys };
}

export interface RemoteBridgeApprovalDeps {
  identity: DeviceIdentity;
  /** POST /device/verify with exactly these lookups. */
  verifyLookups(lookups: string[]): Promise<DeviceCodeInfo>;
  /** A freshly verified chain this device may sign against. */
  chainForApproval(): Promise<VerifiedChain>;
  /** Runs fn with the current keyring bytes (zeroed afterwards). */
  withKeyringBytes<T>(chain: VerifiedChain, fn: (bytes: Uint8Array) => Promise<T>): Promise<T>;
  /** POST /device/approve. Returns the hub_observed bridge id. */
  approve(body: BridgeApprovalBody): Promise<string>;
  /** Waits until the approved bridge has connected to receive its key. */
  waitForBridge(bridgeId: string): Promise<void>;
  /** A fresh verified chain that includes the new approval. */
  chainAfter(): Promise<VerifiedChain>;
  /** Delivers the keyring (unseal v2) with the pair_mac for the bridge's first pin. */
  deliver(bridgeId: string, chain: VerifiedChain, opts: { identityPublicKey: string; expectedPublicKey: string; pairMac: string }): Promise<void>;
}

export interface RemoteBridgeApprovalOutcome {
  bridgeId: string;
  deviceId: string;
}

export async function approveRemoteBridge(pairing: RemoteBridgePairing, label: string, deps: RemoteBridgeApprovalDeps): Promise<RemoteBridgeApprovalOutcome> {
  const info = await deps.verifyLookups([pairing.keys.lookup]);
  if (info.kind !== 'bridge') throw new FlowRefused('Not a remote bridge pairing request');
  // Nothing is signed or sealed before this check passes.
  const verified = await checkRemoteBridgeCodeInfo(info as BridgeCodeInfo, pairing.keys, { pairSalt: pairing.pairSalt, hubOrigin: pairing.hubOrigin });
  const chain = await deps.chainForApproval();
  const built = await deps.withKeyringBytes(chain, (bytes) => buildRemoteBridgeApproval(deps.identity, chain, verified, label, bytes));
  const bridgeId = await deps.approve({ pair_lookup: pairing.keys.lookup, approve: true, vault_approval: built.vault_approval, new_bridge_label: label });
  if (!bridgeId) throw new Error('The hub did not report the approved bridge id.');
  await deps.waitForBridge(bridgeId);
  const after = await deps.chainAfter();
  const pairMac = await pairApproveMac(pairing.keys, built.statement, after.rootSignPub);
  await deps.deliver(bridgeId, after, { identityPublicKey: verified.identityPub, expectedPublicKey: verified.ecdhPub, pairMac });
  return { bridgeId, deviceId: built.subjectDeviceId };
}
