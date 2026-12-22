// State-at-rest crypto (C2.2; plan rev 3 §2.3). Web Crypto only (Workers and Node).
//
// Per-owner keys come from the STATE_KEY Worker secret with HKDF-SHA256 (salt
// "heimdall-cf-state-v1", info = purpose|owner): one AES-256-GCM key for sealing and
// one HMAC-SHA256 key for the plaintext digest. Two subkeys rather than one key used
// for two algorithms. Every seal draws a fresh random 96-bit nonce; the stored form is
// nonce || ciphertext+tag.

import type { Bytes } from './types.ts';

const utf8 = new TextEncoder();
const SALT = utf8.encode('heimdall-cf-state-v1');
export const NONCE_BYTES = 12;

export interface OwnerKeys {
  aes: CryptoKey;
  mac: CryptoKey;
}

/** STATE_KEY: 64 hex chars (32 bytes). Anything else is refused. */
export function parseStateKey(raw: unknown): Bytes | null {
  if (typeof raw !== 'string' || !/^[0-9a-fA-F]{64}$/.test(raw)) return null;
  const out = new Uint8Array(32);
  for (let i = 0; i < 32; i++) out[i] = parseInt(raw.slice(i * 2, i * 2 + 2), 16);
  return out;
}

export async function deriveOwnerKeys(stateKey: Bytes, owner: string): Promise<OwnerKeys> {
  const ikm = await crypto.subtle.importKey('raw', stateKey, 'HKDF', false, ['deriveKey']);
  const aes = await crypto.subtle.deriveKey(
    { name: 'HKDF', hash: 'SHA-256', salt: SALT, info: utf8.encode(`aes|${owner}`) },
    ikm, { name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt'],
  );
  const mac = await crypto.subtle.deriveKey(
    { name: 'HKDF', hash: 'SHA-256', salt: SALT, info: utf8.encode(`mac|${owner}`) },
    ikm, { name: 'HMAC', hash: 'SHA-256', length: 256 }, false, ['sign'],
  );
  return { aes, mac };
}

export async function seal(keys: OwnerKeys, plaintext: Bytes, aad: string, nonce: Bytes): Promise<Bytes> {
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce, additionalData: utf8.encode(aad) }, keys.aes, plaintext));
  const out = new Uint8Array(nonce.length + ct.length);
  out.set(nonce, 0);
  out.set(ct, nonce.length);
  return out;
}

/** Open a sealed value; null when it does not authenticate (wrong AAD, key or bytes). */
export async function open(keys: OwnerKeys, sealed: unknown, aad: string): Promise<Bytes | null> {
  if (!(sealed instanceof Uint8Array) || sealed.length < NONCE_BYTES + 16) return null;
  try {
    return new Uint8Array(await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: (sealed as Bytes).subarray(0, NONCE_BYTES), additionalData: utf8.encode(aad) },
      keys.aes, (sealed as Bytes).subarray(NONCE_BYTES),
    ));
  } catch {
    return null;
  }
}

export async function macHex(keys: OwnerKeys, data: Bytes): Promise<string> {
  const sig = new Uint8Array(await crypto.subtle.sign('HMAC', keys.mac, data));
  return Array.from(sig, (x) => x.toString(16).padStart(2, '0')).join('');
}
