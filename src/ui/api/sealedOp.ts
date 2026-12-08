/**
 * Sealed bridge operations. A Hub command that runs, writes, deletes or approves
 * something on a bridge carries `sealed_op`: a document sealed on this device under
 * the vault key, bound to one bridge process, one operation and one target, and
 * usable once within a minute. The bridge reads the operation's parameters from the
 * seal only (src/bridge/sealed_op.odin), so the Hub relays it but cannot change it.
 */
import { cookieJsonFetch } from './cookieFetch';
import { encryptVaultCommand, getActiveVaultKey } from '../utils/vaultContent';

export function randomHex(bytes: number): string {
  return Array.from(crypto.getRandomValues(new Uint8Array(bytes)), (b) => b.toString(16).padStart(2, '0')).join('');
}

/**
 * The bridge's current unseal boot id (relayed by the hub from its hello). A sealed
 * command is bound to it, so the request is refused when it is unknown.
 */
export async function fetchBridgeBootId(bridgeId: string): Promise<string> {
  const rec: any = await cookieJsonFetch(`/bridges/${encodeURIComponent(bridgeId)}/public-key`);
  const bootId = String(rec?.unseal_boot_id || '');
  if (!/^[0-9a-f]{1,64}$/.test(bootId)) throw new Error(`Bridge ${bridgeId} has not announced a boot id; it must be online to take a sealed command`);
  return bootId;
}

export const SEAL_LOCKED_MESSAGE = 'Unlock this device first. This change is sealed here, so only your bridge can read it.';

/**
 * Seals one operation for `bridgeId`. `kind` is the bridge command type and `target`
 * the id the command names (a blocker, a root, a session, or the bridge itself);
 * `params` are the values the bridge will act on.
 */
export async function sealBridgeOp(bridgeId: string, kind: string, target: string, params: Record<string, unknown>, now: () => number = Date.now): Promise<string> {
  const key = getActiveVaultKey();
  if (!key) throw new Error(SEAL_LOCKED_MESSAGE);
  if (!bridgeId || !target) throw new Error('The bridge must be connected before this change.');
  const bootId = await fetchBridgeBootId(bridgeId);
  if (getActiveVaultKey() !== key) throw new Error('The device keyring changed. Try again.');
  const doc = { bridge_id: bridgeId, session_id: target, kind, boot_id: bootId, nonce: randomHex(16), timestamp: now(), params };
  return encryptVaultCommand(JSON.stringify(doc), key);
}
