import type { Bytes } from './types.ts';
// POST /v1/enrol (C2.3; plan rev 3 §2.4): the browser hands the Worker a hub-signed
// one-time ticket and the pairing code S it drew. S and pair_salt live only in this
// request's memory and go only into the container's start env (per call); they are
// never written to storage, logged, or returned, at any step. The answer is exactly
// {accepted: true}. CORS allows only the pinned UI origins.

import { isHub } from './auth.ts';
import type { OpResult } from './bridge.ts';
import { verifyTicket, type Ticket } from './ticket.ts';

export const ENROL_PATH = '/v1/enrol';
export const ENROL_BODY_CAP = 4096;
const CODE_RE = /^[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{2}$/;
const SALT_RE = /^[0-9a-f]{32}$/;

export interface EnrolConfig {
  hubKey: unknown;
  workerOrigin: string;
  uiOrigins: string[];
  ticketKey: CryptoKey | null;
  now: () => number;
}

/** Runs the enrolment in the owner's DO. */
export type EnrolCall = (ticket: Ticket, code: string, pairSalt: string) => Promise<OpResult>;

/** UI_ORIGINS: https origins only (http only for localhost / 127.0.0.1, for dev). */
export function parseOrigins(raw: unknown): string[] {
  if (typeof raw !== 'string') return [];
  return raw.split(',').map((s) => s.trim()).filter((s) =>
    /^https:\/\/[^/\s]+$/.test(s) || /^http:\/\/(localhost|127\.0\.0\.1)(:[0-9]{1,5})?$/.test(s));
}

function cors(origin: string): Record<string, string> {
  return { 'Access-Control-Allow-Origin': origin, Vary: 'Origin' };
}

/** Exactly {ticket, code, pair_salt}, all strings in their formats; else null. */
export function parseEnrolBody(bytes: Bytes): { ticket: string; code: string; pair_salt: string } | null {
  let v: unknown;
  try {
    v = JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    return null;
  }
  if (typeof v !== 'object' || v === null || Array.isArray(v)) return null;
  const o = v as Record<string, unknown>;
  const keys = Object.keys(o).sort();
  if (keys.length !== 3 || keys[0] !== 'code' || keys[1] !== 'pair_salt' || keys[2] !== 'ticket') return null;
  if (typeof o.ticket !== 'string' || typeof o.code !== 'string' || typeof o.pair_salt !== 'string') return null;
  if (!CODE_RE.test(o.code) || !SALT_RE.test(o.pair_salt)) return null;
  return { ticket: o.ticket, code: o.code, pair_salt: o.pair_salt };
}

export async function handleEnrol(
  method: string, origin: string | null, authorization: string | null,
  readBody: (cap: number) => Promise<Bytes | null>, cfg: EnrolConfig, call: EnrolCall,
): Promise<OpResult & { headers?: Record<string, string> }> {
  if (isHub(authorization, cfg.hubKey)) return { status: 403, body: { error: 'forbidden' } };
  const allowed = origin !== null && cfg.uiOrigins.includes(origin);
  if (method === 'OPTIONS') {
    if (!allowed) return { status: 403, body: { error: 'forbidden' } };
    return {
      status: 204, body: {},
      headers: { ...cors(origin!), 'Access-Control-Allow-Methods': 'POST', 'Access-Control-Allow-Headers': 'content-type', 'Access-Control-Max-Age': '600' },
    };
  }
  if (method !== 'POST') return { status: 405, body: { error: 'method_not_allowed' } };
  if (!allowed) return { status: 403, body: { error: 'forbidden' } };
  const headers = cors(origin!);
  try {
    const bytes = await readBody(ENROL_BODY_CAP);
    const body = bytes ? parseEnrolBody(bytes) : null;
    if (!body) return { status: 400, body: { error: 'bad_request' }, headers };
    if (!cfg.ticketKey) return { status: 500, body: { error: 'internal' }, headers };
    const ticket = await verifyTicket(body.ticket, cfg.ticketKey, cfg.workerOrigin, cfg.now());
    if (!ticket) return { status: 401, body: { error: 'invalid_ticket' }, headers };
    const r = await call(ticket, body.code, body.pair_salt);
    return { status: r.status, body: r.status === 200 ? { accepted: true } : r.body, headers };
  } catch {
    console.error('remote-bridge: enrol failed');
    return { status: 500, body: { error: 'internal' }, headers };
  }
}
