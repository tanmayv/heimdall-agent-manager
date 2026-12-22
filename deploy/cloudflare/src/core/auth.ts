// Credentials: the hub's bearer key for the control routes, compared in constant time.
// The key is a Worker secret and never logged.

const utf8 = new TextEncoder();

/** Constant-time equality over the UTF-8 bytes (length leaks only via a mismatch). */
export function constantTimeEqual(a: string, b: string): boolean {
  const x = utf8.encode(a);
  const y = utf8.encode(b);
  let diff = x.length ^ y.length;
  const n = Math.max(x.length, y.length);
  for (let i = 0; i < n; i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}

/** The bearer token of an Authorization header, or null. */
export function bearerToken(header: string | null | undefined): string | null {
  if (!header) return null;
  const m = /^Bearer ([^\s]+)$/.exec(header);
  return m ? m[1] : null;
}

/** True only when the request carries exactly the configured hub key (at least 32 chars). */
export function isHub(header: string | null | undefined, hubKey: unknown): boolean {
  if (typeof hubKey !== 'string' || hubKey.length < 32) return false;
  const tok = bearerToken(header);
  return tok !== null && constantTimeEqual(tok, hubKey);
}

export function toHex(b: Uint8Array): string {
  return Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');
}

/** SHA-256 as lowercase hex (Web Crypto; available in Workers and Node). */
export async function sha256Hex(s: string): Promise<string> {
  return toHex(new Uint8Array(await crypto.subtle.digest('SHA-256', utf8.encode(s))));
}
