// Enrol tickets (C2.3; plan rev 3 §2.4). The hub (C6) signs a one-time ticket for a
// browser to hand to this Worker with the pairing code S.
//
// Wire form:  <b64url(payload JSON)>.<b64url(signature)>
// Signature:  ECDSA P-256, SHA-256, raw r||s (64 bytes), over the UTF-8 bytes of
//             TICKET_DOMAIN + "." + <b64url(payload JSON)>   (domain-separated)
// Payload:    {v: 1, aud, owner, bridge_slot, exp, nonce}
//             aud   this Worker deployment's origin (WORKER_ORIGIN)
//             exp   unix seconds; in the future and at most TICKET_MAX_AHEAD_S ahead
//             nonce 16..64 chars [A-Za-z0-9_-], single use (the owner's DO records it)
// Public key: the HUB_TICKET_PUBLIC_KEY var, b64url of the raw uncompressed P-256
//             point (65 bytes, 0x04 || X || Y).
// tests/fixtures/enrol_ticket.json (repo root) is the shared fixture for C6's hub-side minting.

export const TICKET_DOMAIN = 'heimdall-enrol-ticket-v1';
export const TICKET_MAX_AHEAD_S = 10 * 60;
const OWNER_RE = /^[A-Za-z0-9_-]{1,128}$/;
const NONCE_RE = /^[A-Za-z0-9_-]{16,64}$/;
const SLOT_RE = /^[A-Za-z0-9_-]{1,64}$/;
import type { Bytes } from './types.ts';

const utf8 = new TextEncoder();

export function b64urlDecode(s: string): Bytes | null {
  if (!/^[A-Za-z0-9_-]*$/.test(s)) return null;
  const pad = s.length % 4 === 2 ? '==' : s.length % 4 === 3 ? '=' : s.length % 4 === 0 ? '' : null;
  if (pad === null) return null;
  try {
    const bin = atob(s.replace(/-/g, '+').replace(/_/g, '/') + pad);
    return Uint8Array.from(bin, (c) => c.charCodeAt(0)) as Bytes;
  } catch {
    return null;
  }
}

export function b64urlEncode(b: Uint8Array): string {
  let bin = '';
  for (const x of b) bin += String.fromCharCode(x);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

/** Import HUB_TICKET_PUBLIC_KEY; null when it is not a P-256 raw point. */
export async function importTicketKey(raw: unknown): Promise<CryptoKey | null> {
  if (typeof raw !== 'string') return null;
  const bytes = b64urlDecode(raw.trim());
  if (!bytes || bytes.length !== 65 || bytes[0] !== 4) return null;
  try {
    return await crypto.subtle.importKey('raw', bytes, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
  } catch {
    return null;
  }
}

export interface Ticket {
  owner: string;
  bridge_slot: string;
  nonce: string;
  exp: number; // unix seconds
}

/** Verify a ticket; null for anything invalid (one answer, no oracle). */
export async function verifyTicket(ticket: unknown, key: CryptoKey, aud: string, nowMs: number): Promise<Ticket | null> {
  if (typeof ticket !== 'string' || ticket.length > 2048) return null;
  const parts = ticket.split('.');
  if (parts.length !== 2) return null;
  const [payloadB64, sigB64] = parts;
  const sig = b64urlDecode(sigB64);
  const payloadBytes = b64urlDecode(payloadB64);
  if (!sig || sig.length !== 64 || !payloadBytes) return null;
  const ok = await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, sig, utf8.encode(`${TICKET_DOMAIN}.${payloadB64}`));
  if (!ok) return null;
  let p: Record<string, unknown>;
  try {
    p = JSON.parse(new TextDecoder().decode(payloadBytes));
  } catch {
    return null;
  }
  if (typeof p !== 'object' || p === null || Array.isArray(p)) return null;
  const { v, aud: a, owner, bridge_slot, exp, nonce } = p as Record<string, unknown>;
  if (v !== 1 || a !== aud) return null;
  if (typeof owner !== 'string' || !OWNER_RE.test(owner)) return null;
  if (typeof bridge_slot !== 'string' || !SLOT_RE.test(bridge_slot)) return null;
  if (typeof nonce !== 'string' || !NONCE_RE.test(nonce)) return null;
  if (typeof exp !== 'number' || !Number.isSafeInteger(exp)) return null;
  const now = Math.floor(nowMs / 1000);
  if (exp <= now || exp > now + TICKET_MAX_AHEAD_S) return null;
  return { owner, bridge_slot, nonce, exp };
}
