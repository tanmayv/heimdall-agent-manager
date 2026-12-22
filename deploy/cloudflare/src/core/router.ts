// Routing for the hub control plane (C2.1). The hub's credential reaches exactly four
// operations; every other path or method gets 403 with the hub key and 401 without.
// There is deliberately no route that exports state, sets the image or command, or
// passes environment variables (P-cloud3 §4.1 item 6).

import { isHub } from './auth.ts';

export type ControlOp = 'start' | 'stop' | 'destroy' | 'status';

const OWNER_RE = /^[A-Za-z0-9_.:-]{1,128}$/;

export function validOwner(id: string): boolean {
  return OWNER_RE.test(id);
}

export type Route =
  | { kind: 'control'; owner: string; op: ControlOp }
  | { kind: 'refuse'; status: 401 | 403 | 404; error: string };

const OPS: Record<string, { method: string; op: ControlOp }> = {
  start: { method: 'POST', op: 'start' },
  stop: { method: 'POST', op: 'stop' },
  destroy: { method: 'POST', op: 'destroy' },
  status: { method: 'GET', op: 'status' },
};

/** Decide what a request may do. Only /v1/u/<owner>/<op> exists for the hub. */
export function routeControl(method: string, pathname: string, authorization: string | null, hubKey: string): Route {
  const parts = pathname.split('/').filter(Boolean);
  const isControlPath = parts.length === 4 && parts[0] === 'v1' && parts[1] === 'u';
  if (!isHub(authorization, hubKey)) return { kind: 'refuse', status: 401, error: 'unauthorized' };
  if (!isControlPath) return { kind: 'refuse', status: 403, error: 'forbidden' };
  let owner: string;
  try {
    owner = decodeURIComponent(parts[2]);
  } catch {
    return { kind: 'refuse', status: 403, error: 'forbidden' };
  }
  const spec = OPS[parts[3]];
  if (!spec || spec.method !== method || !validOwner(owner)) return { kind: 'refuse', status: 403, error: 'forbidden' };
  return { kind: 'control', owner, op: spec.op };
}
