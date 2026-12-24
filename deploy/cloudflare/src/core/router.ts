import type { Bytes } from './types.ts';
// Routing for the hub control plane (C2.1). The hub's credential reaches exactly four
// operations; every other path or method gets 403 with the hub key and 401 without.
// There is deliberately no route that exports state, sets the image or command, or
// passes environment variables (P-cloud3 §4.1 item 6). The container's state routes
// (/v1/c/<owner>/state, C2.2) take the container's state token and refuse the hub
// key; browser enrolment (POST /v1/enrol, C2.3) takes a hub-signed ticket from a
// pinned UI origin and refuses the hub key.

import { bearerToken, isHub } from './auth.ts';
import type { OpResult } from './bridge.ts';
import { STATE_CAP_BYTES, type StateResult } from './state.ts';
import { ENROL_PATH, handleEnrol, type EnrolCall, type EnrolConfig } from './enrol.ts';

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

// ---- the container's state routes (C2.2) -------------------------------------------

const STATE_RE = /^\/v1\/c\/([^/]+)\/state(?:\/([0-9]{1,15}))?$/;

export type StateOp = 'get' | 'put';

export type StateRoute =
  | { kind: 'state'; owner: string; op: StateOp; gen: number; token: string }
  | { kind: 'refuse'; status: 401 | 403 | 404; error: string };

/** null: not a state path. The hub key is refused here (403): it never reaches state. */
export function routeState(method: string, pathname: string, authorization: string | null, hubKey: unknown): StateRoute | null {
  const m = STATE_RE.exec(pathname);
  if (!m) return null;
  if (isHub(authorization, hubKey)) return { kind: 'refuse', status: 403, error: 'forbidden' };
  const token = bearerToken(authorization);
  if (token === null) return { kind: 'refuse', status: 401, error: 'unauthorized' };
  if (!validOwner(m[1])) return { kind: 'refuse', status: 404, error: 'not_found' };
  if (method === 'GET' && m[2] === undefined) return { kind: 'state', owner: m[1], op: 'get', gen: 0, token };
  if (method === 'PUT' && m[2] !== undefined) return { kind: 'state', owner: m[1], op: 'put', gen: Number(m[2]), token };
  return { kind: 'refuse', status: 404, error: 'not_found' };
}

export type StateCall = (owner: string, op: StateOp, token: string, gen: number, body: Bytes) => Promise<StateResult>;

/** Reads the request body, at most `cap` bytes; null when it is larger. */
export type BodyReader = (cap: number) => Promise<Bytes | null>;

/**
 * All of the Worker's request handling: state routes for the container, control
 * routes for the hub. Errors become a generic 500 (no exception text is echoed or
 * logged).
 */
export async function handleRequest(
  method: string, pathname: string, authorization: string | null, hubKey: unknown,
  readBody: BodyReader, control: ControlCall, state: StateCall,
  enrol?: { origin: string | null; cfg: EnrolConfig; call: EnrolCall },
): Promise<StateResult> {
  if (pathname === ENROL_PATH) {
    if (!enrol) return { status: 404, body: { error: 'not_found' } };
    return handleEnrol(method, enrol.origin, authorization, readBody, enrol.cfg, enrol.call);
  }
  const sr = routeState(method, pathname, authorization, hubKey);
  if (sr === null) return handleControl(method, pathname, authorization, hubKey, control);
  if (sr.kind === 'refuse') return { status: sr.status, body: { error: sr.error } };
  try {
    let body = new Uint8Array(0);
    if (sr.op === 'put') {
      const read = await readBody(STATE_CAP_BYTES);
      if (read === null) return { status: 413, body: { error: 'too_large', cap: STATE_CAP_BYTES } };
      body = read;
    }
    return await state(sr.owner, sr.op, sr.token, sr.gen, body);
  } catch {
    console.error(`remote-bridge: state ${sr.op} failed`);
    return { status: 500, body: { error: 'internal' } };
  }
}
