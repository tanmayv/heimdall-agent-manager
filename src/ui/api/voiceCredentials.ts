import { cookieJsonFetch, cookieMutation } from './cookieFetch';
import { encryptVaultText, getActiveVaultKey } from '../utils/vaultCrypto';

export type VoiceCredentials = {
  api_key: string;
  secret_headers: ReadonlyArray<{ name: string; value: string }>;
};

/** Relay only ciphertext, bound to the currently resolved execution bridge and boot. */
export async function saveVoiceCredentials(providerId: string, revision: string, credentials: VoiceCredentials) {
  const keyring = getActiveVaultKey();
  if (!keyring) throw new Error('Unlock this device before saving voice credentials.');
  const path = '/voice/providers/' + encodeURIComponent(providerId);
  const target = await cookieJsonFetch(path + '/target');
  if (!revision || target?.connection_revision !== revision) {
    throw new Error('The voice connection changed. Reopen the provider and re-enter its credentials.');
  }
  const bridgeId = String(target?.bridge_id || '');
  if (!bridgeId) throw new Error('No execution bridge is available for this voice provider.');
  const bridge = await cookieJsonFetch('/bridges/' + encodeURIComponent(bridgeId) + '/public-key');
  const bootId = String(bridge?.unseal_boot_id || '');
  if (!bootId) throw new Error('Connect the execution bridge before saving voice credentials.');
  if (getActiveVaultKey() !== keyring) throw new Error('The device keyring changed. Try again.');

  const version = crypto.randomUUID();
  const sealed = await encryptVaultText(JSON.stringify({
    provider_id: providerId,
    bridge_id: bridgeId,
    boot_id: bootId,
    version,
    nonce: crypto.randomUUID(),
    ts: Date.now(),
    body: { api_key: credentials.api_key, secret_headers: credentials.secret_headers },
  }), keyring);

  if (getActiveVaultKey() !== keyring) throw new Error('The device keyring changed. Try again.');
  return cookieMutation(path + '/secrets', 'PUT', { bridge_id: bridgeId, version, sealed, connection_revision: revision });
}
