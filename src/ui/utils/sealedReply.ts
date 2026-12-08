// Sealed bridge replies (src/bridge/sealed_reply.odin). A bridge sends directory
// listings, file stats, quick-open and text-search matches and repository reads (changed files,
// diffs, history) as one vault envelope the Hub relays but cannot read:
//
//   { type, command_id, ok, error, sealed: 'vault:v2:...' }
//
// openSealedReply opens it on this device and returns the reply it seals, so callers
// keep reading the same fields as before. A reply without `sealed` (an older bridge,
// or a refusal such as vault_locked) is returned unchanged.

import { decryptVaultText, getActiveVaultKey, isVaultArmored, type VaultKeyring } from './vaultCrypto.ts';

export async function openSealedReply<T = any>(data: any, keyring?: VaultKeyring | null): Promise<T> {
  if (!data || typeof data !== 'object' || typeof data.sealed !== 'string') return data as T;
  if (!isVaultArmored(data.sealed)) throw new Error('The bridge reply is not sealed');
  const kr = keyring ?? getActiveVaultKey();
  if (!kr) throw new Error('Unlock the vault on this device to view files from this bridge');
  const opened = JSON.parse(await decryptVaultText(data.sealed, kr));
  // The seal covers the reply type too, so a reply for another command is refused.
  if (!opened || typeof opened !== 'object' || opened.type !== data.type) {
    throw new Error('The bridge reply does not match the request');
  }
  return opened as T;
}
