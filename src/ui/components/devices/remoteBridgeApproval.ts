// Production wiring of the remote (cloud) bridge approval (C11.5). The settings page
// (C6.2, utils/remoteBridgeCeremony.ts) draws a pairing with drawRemoteBridgePairing,
// hands `pairing.code` to the cloud Worker at its pinned origin, then calls
// approveRemoteBridgeEnrollment with the Enable answer's bridge and nonce. The steps and
// their order live in utils/remoteBridgePairing.ts; this file only supplies the real
// hub calls, mirroring approveBridgeEnrollment (bridgeApproval.ts) for local bridges.

import { postApproveBridge, verifyPairLookups } from '../../api/endpoints/vaultDevices';
import { fetchBridgeUnsealTarget, unsealBridge } from '../../api/endpoints/bridges';
import { waitForEnrollingBridge } from './bridgeApproval';
import { approveRemoteBridge, waitForRemoteGrant, type RemoteBridgeApprovalOutcome, type RemoteBridgePairing, type RemoteBridgeTarget } from '../../utils/remoteBridgePairing';
import { deliverKeyringToBridge } from '../../utils/vaultBridgeDelivery';
import { withKeyringBytes } from '../../utils/vaultKeyringSession';
import { currentDeviceIdentity, deviceSignerContext, fetchVerifiedChain, verifiedChainForApproval } from '../../services/deviceVault';

export { drawRemoteBridgePairing, type RemoteBridgePairing, type RemoteBridgeTarget } from '../../utils/remoteBridgePairing';

export async function approveRemoteBridgeEnrollment(pairing: RemoteBridgePairing, label: string, onProgress: (message: string) => void, waitSignal?: AbortSignal, target: RemoteBridgeTarget = {}): Promise<RemoteBridgeApprovalOutcome> {
  const identity = currentDeviceIdentity();
  if (!identity || !deviceSignerContext()) throw new Error('This device is not ready to approve.');
  return approveRemoteBridge(pairing, label, {
    identity,
    // The container authorises once it has booted: wait for its grant to appear.
    verifyLookups: ([lookup]) => waitForRemoteGrant(verifyPairLookups, lookup, {
      signal: waitSignal,
      onWait: (s) => onProgress(`Waiting for your cloud bridge to ask for approval (${s} s)…`),
    }),
    chainForApproval: () => { onProgress('Verifying your device directory…'); return verifiedChainForApproval(); },
    withKeyringBytes: (chain, fn) => withKeyringBytes(fn, chain),
    approve: async (body) => String((await postApproveBridge(body))?.hub_observed?.bridge_id || ''),
    waitForBridge: (bridgeId) => waitForEnrollingBridge(bridgeId, onProgress, waitSignal),
    chainAfter: async () => (await fetchVerifiedChain()).chain,
    deliver: async (bridgeId, chain, opts) => {
      onProgress('Delivering the vault key to the cloud bridge…');
      const expected = opts.expectedPublicKey.trim().toLowerCase();
      await deliverKeyringToBridge(bridgeId, chain, {
        fetchTarget: (id) => fetchBridgeUnsealTarget(id, true),
        dispatch: unsealBridge,
        withKeyringBytes: (fn) => withKeyringBytes(fn, chain),
      }, { enrollment: true, identityPublicKey: opts.identityPublicKey, expectedPublicKey: opts.expectedPublicKey, extra: { enrollment: true, expected_public_key: expected, pair_mac: opts.pairMac } });
    },
  }, target);
}
