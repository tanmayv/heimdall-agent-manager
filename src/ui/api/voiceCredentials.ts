import { cookieJsonFetch, cookieMutation } from './cookieFetch';
import { encryptVaultCommand, getActiveVaultKey } from '../utils/vaultCrypto';
import type { VoiceModel } from './voice';

export type VoiceCredentials = {
  api_key: string;
  secret_headers: ReadonlyArray<{ name: string; value: string }>;
};

const discoveryPath = '/voice/discovery';

export async function discoverVoiceChoices(
  configJson: string, providerId: string | undefined, credentials: VoiceCredentials | undefined, signal: AbortSignal,
): Promise<{ ok: boolean; error: string; models?: VoiceModel[]; voices?: string[] }> {
  const body = { config_json: configJson, provider_id: providerId };
  const post = (path: string, data: object) => cookieJsonFetch(path, {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(data), signal,
  });
  if (!credentials) return post(discoveryPath, body);

  const keyring = getActiveVaultKey();
  if (!keyring) throw new Error('Unlock this device to load choices with credentials.');
  const target = await post(discoveryPath + '/target', body);
  const bridgeId = String(target?.bridge_id || '');
  if (!bridgeId) throw new Error('No execution bridge is available for this voice provider.');
  const bridge = await cookieJsonFetch('/bridges/' + encodeURIComponent(bridgeId) + '/public-key', { signal });
  const bootId = String(bridge?.unseal_boot_id || '');
  if (!bootId) throw new Error('Connect the execution bridge to load choices.');

  const runId = String(target?.run_id || '');
  const generation = Number(target?.generation ?? 0);
  if (!Number.isSafeInteger(generation) || (runId ? generation <= 0 || !/^[A-Za-z0-9_-]+$/.test(runId) : generation !== 0)) {
    throw new Error('The execution app changed. Refresh choices.');
  }
  // Same framing as bridge_voice_verified_draft. The final field is the exact draft.
  const binding = runId + '\n' + generation + '\n' + configJson;
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(binding));
  const version = Array.from(new Uint8Array(digest), byte => byte.toString(16).padStart(2, '0')).join('');
  if (getActiveVaultKey() !== keyring) throw new Error('The device keyring changed. Try again.');
  const sealed = await encryptVaultCommand(JSON.stringify({
    provider_id: 'voice_discovery', bridge_id: bridgeId, boot_id: bootId,
    version, nonce: crypto.randomUUID(), ts: Date.now(), body: credentials,
  }), keyring);
  if (getActiveVaultKey() !== keyring) throw new Error('The device keyring changed. Try again.');
  return post(discoveryPath, { ...body, bridge_id: bridgeId, sealed });
}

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
  const sealed = await encryptVaultCommand(JSON.stringify({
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
