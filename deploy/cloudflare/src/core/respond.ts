// The router's result as a fetch Response. In core so node --test covers it: the
// adapter (src/index.ts) cannot run there, and the local harness writes its own replies.
import type { Bytes } from './types.ts';

export function toResponse(r: { status: number; body?: unknown; bytes?: Bytes; headers?: Record<string, string> }): Response {
  if (r.bytes) return new Response(r.bytes, { status: r.status, headers: { ...r.headers, 'content-type': 'application/octet-stream' } });
  // 204 (the CORS preflight) may not carry a body: Response.json would throw.
  if (r.status === 204) return new Response(null, { status: 204, headers: r.headers });
  return Response.json(r.body, { status: r.status, headers: r.headers });
}
