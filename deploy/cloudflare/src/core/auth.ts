// Hub authentication for the control routes: Authorization: Bearer <HUB_KEY>,
// compared in constant time. The key is a Worker secret and never logged.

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

/** True only when the request carries exactly the configured, non-empty hub key. */
export function isHub(header: string | null | undefined, hubKey: string): boolean {
  const tok = bearerToken(header);
  return hubKey.length >= 32 && tok !== null && constantTimeEqual(tok, hubKey);
}
