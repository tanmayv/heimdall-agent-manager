// Routing for the hub control plane (C2.1). The hub's credential reaches exactly four
// operations; every other path or method gets 403 with the hub key and 401 without.
// There is deliberately no route that exports state, sets the image or command, or
// passes environment variables (P-cloud3 §4.1 item 6). The container's state routes
// (/v1/c/..., C2.2) and browser enrolment (/v1/enrol, C2.3) are not open yet.

import { isHub } from './auth.ts';
import type { OpResult } from './bridge.ts';

export type ControlOp = 'start' | 'stop' | 'destroy' | 'status';

/** The hub's user-id shape. The owner is the DO name and part of HEIMDALL_STATE_URL. */
const OWNER_RE = /^[A-Za-z0-9_-]{1,128}$/;
const CONTROL_RE = /^\/v1\/u\/([^/]+)\/([a-z]+)$/;

export function validOwner(id: string): boolean {
  return OWNER_RE.test(id);
}

export type Route =
  | { kind: 'control'; owner: string; op: ControlOp }
  | { kind: 'refuse'; status: 401 | 403; error: string };

const OPS: Record<string, { method: string; op: ControlOp }> = {
  start: { method: 'POST', op: 'start' },
  stop: { method: 'POST', op: 'stop' },
  destroy: { method: 'POST', op: 'destroy' },
  status: { method: 'GET', op: 'status' },
};

/** Decide what a request may do. Only /v1/u/<owner>/<op> exists for the hub (exact match). */
export function routeControl(method: string, pathname: string, authorization: string | null, hubKey: unknown): Route {
  if (!isHub(authorization, hubKey)) return { kind: 'refuse', status: 401, error: 'unauthorized' };
  const m = CONTROL_RE.exec(pathname);
  const spec = m ? OPS[m[2]] : undefined;
  if (!m || !spec || spec.method !== method || !validOwner(m[1])) return { kind: 'refuse', status: 403, error: 'forbidden' };
  return { kind: 'control', owner: m[1], op: spec.op };
}

/** Runs one operation on the owner's DO. */
export type ControlCall = (owner: string, op: ControlOp) => Promise<OpResult>;

/**
 * The Worker's request handling, independent of Cloudflare types: route, run, map to a
 * response. Errors become a generic 500: no exception text, header or body is echoed
 * or logged.
 */
export async function handleControl(method: string, pathname: string, authorization: string | null, hubKey: unknown, call: ControlCall): Promise<OpResult> {
  const route = routeControl(method, pathname, authorization, hubKey);
  if (route.kind === 'refuse') return { status: route.status, body: { error: route.error } };
  try {
    return await call(route.owner, route.op);
  } catch {
    console.error(`remote-bridge: ${route.op} failed`);
    return { status: 500, body: { error: 'internal' } };
  }
}
