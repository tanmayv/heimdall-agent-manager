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
//      standing keyring wrap sealed to the verified wrap key (attached to the Enable
//      answer's bridge and tied to its nonce, C6.2), wait for the bridge to connect,
//      and deliver the keyring with the pair_mac it checks on its first pin.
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

/**
 * What the hub's Enable answered for this ceremony (C6.2; plan §3.1, §3.2 step 5).
 * `targetBridgeId` is the record's `attach_bridge_id`: re-enable and Set up again
 * attach to that bridge, so its fleet rows and task pins stay valid ('' or absent: a
 * first enrolment, registered under the label). `enrolNonce` is the Enable marker the
 * approval is tied to; the hub refuses an approval whose ceremony was cancelled,
 * taken over or expired.
 */
export interface RemoteBridgeTarget {
  targetBridgeId?: string;
  enrolNonce?: string;
}

/** The /device/approve body: an attach names the bridge, a first enrolment its label. */
export function remoteBridgeApprovalBody(lookup: string, vaultApproval: BridgeApprovalBody['vault_approval'], label: string, target: RemoteBridgeTarget = {}): BridgeApprovalBody {
  const attach = (target.targetBridgeId ?? '').trim();
  const nonce = (target.enrolNonce ?? '').trim();
  return {
    pair_lookup: lookup, approve: true, vault_approval: vaultApproval,
    ...(attach ? { target_bridge_id: attach } : { new_bridge_label: label }),
    ...(nonce ? { enrol_nonce: nonce } : {}),
  };
}

/**
 * Polls /device/verify until the cloud bridge's grant appears: the Worker has only just
 * started the container, which authorises once it has booted. "No such grant yet"
 * (404) and the hub's per-IP verify budget (429; 10 a minute by default) mean wait;
 * any other refusal ends the wait at once, and so do the signal and the deadline. The
 * gaps grow (2, 2, 3, 5, then 7 s) so a slow boot stays inside the verify budget.
 */
export const REMOTE_GRANT_POLL_MS = [2000, 2000, 3000, 5000, 7000];

export async function waitForRemoteGrant(verify: (lookups: string[]) => Promise<DeviceCodeInfo>, lookup: string, opts: { signal?: AbortSignal; timeoutMs?: number; pollMs?: number[]; onWait?: (secondsLeft: number) => void } = {}): Promise<DeviceCodeInfo> {
  const deadline = Date.now() + (opts.timeoutMs ?? 180_000);
  const gaps = opts.pollMs ?? REMOTE_GRANT_POLL_MS;
  for (let attempt = 0; ; attempt += 1) {
    opts.signal?.throwIfAborted();
    opts.onWait?.(Math.max(0, Math.ceil((deadline - Date.now()) / 1000)));
    await new Promise<void>((resolve, reject) => {
      const onAbort = () => { clearTimeout(t); reject(opts.signal!.reason); };
      const t = setTimeout(() => { opts.signal?.removeEventListener('abort', onAbort); resolve(); }, gaps[Math.min(attempt, gaps.length - 1)]);
      opts.signal?.addEventListener('abort', onAbort, { once: true });
    });
    try {
      return await verify([lookup]);
    } catch (err) {
      opts.signal?.throwIfAborted();
      const status = (err as { status?: number })?.status;
      if (status !== 404 && status !== 429) throw err;
      if (Date.now() >= deadline) throw new Error('Your cloud bridge did not ask for approval in time; start again.');
    }
  }
}

export async function approveRemoteBridge(pairing: RemoteBridgePairing, label: string, deps: RemoteBridgeApprovalDeps, target: RemoteBridgeTarget = {}): Promise<RemoteBridgeApprovalOutcome> {
  const info = await deps.verifyLookups([pairing.keys.lookup]);
  if (info.kind !== 'bridge') throw new FlowRefused('Not a remote bridge pairing request');
  // Nothing is signed or sealed before this check passes.
  const verified = await checkRemoteBridgeCodeInfo(info as BridgeCodeInfo, pairing.keys, { pairSalt: pairing.pairSalt, hubOrigin: pairing.hubOrigin });
  const chain = await deps.chainForApproval();
  const built = await deps.withKeyringBytes(chain, (bytes) => buildRemoteBridgeApproval(deps.identity, chain, verified, label, bytes));
  const bridgeId = await deps.approve(remoteBridgeApprovalBody(pairing.keys.lookup, built.vault_approval, label, target));
  if (!bridgeId) throw new Error('The hub did not report the approved bridge id.');
  await deps.waitForBridge(bridgeId);
  const after = await deps.chainAfter();
  const pairMac = await pairApproveMac(pairing.keys, built.statement, after.rootSignPub);
  await deps.deliver(bridgeId, after, { identityPublicKey: verified.identityPub, expectedPublicKey: verified.ecdhPub, pairMac });
  return { bridgeId, deviceId: built.subjectDeviceId };
}
