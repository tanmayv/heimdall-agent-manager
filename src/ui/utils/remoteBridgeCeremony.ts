// The Enable ceremony of a cloud ("remote") bridge, from the browser (C6.2; plan
// docs/plans/c6-settings-onboarding-increments.md §3.2):
//
//   1. POST /remote-bridge/enable: the hub destroys any container of the owner and
//      mints a one-time enrol ticket {ticket, nonce, attach_bridge_id, expires_at};
//   2. this browser draws the pairing code S and pair_salt (drawRemoteBridgePairing);
//   3. POST <Worker origin>/v1/enrol {ticket, code: S, pair_salt}: the Worker starts the
//      container with S. The Worker origin comes from the UI build, never from the hub;
//      S goes ONLY there, never to any hub request;
//   4. approve the bridge's pairing request on this device (C11.5 helper), attached to
//      attach_bridge_id and tied to the ticket's nonce.
//
// Cancel, or a failure after a ticket was minted, ends the ceremony on the hub, which
// destroys the container the Worker started (milestone 1: POST /remote-bridge/disable,
// which clears the Enable marker first; /enable/cancel is milestone 2). Every effect is
// a dependency, so the order and the Worker answer mapping are testable without a hub.

import type { RemoteBridgePairing, RemoteBridgeTarget } from './remoteBridgePairing.ts';
import { isPlanLimitError, planLimitDetails, planLimitMessage } from './planLimit.ts';

/** The Worker's answer, as the panel treats it (plan §3.2 table). */
export type WorkerAnswer = 'accepted' | 'container_active' | 'invalid_ticket' | 'bad_request' | 'internal' | 'unreachable';

/** Why a ceremony ended without a bridge. Each has its own copy in the panel. */
export type CeremonyFailure =
  | 'busy'            // 409 container_active twice
  | 'expired'         // 401 invalid_ticket (also a used ticket, or an approval the hub no longer accepts)
  | 'bad_request'     // 400
  | 'service_failed'  // 500 twice (one automatic retry with a new ticket)
  | 'unreachable'     // network error, including a CORS refusal
  | 'no_worker'       // this build has no Worker origin
  | 'hub_refused'     // the hub refused Enable (reason in `reason`)
  | 'approval_failed' // the device approval did not complete (why in `reason`, when known)
  | 'plan_limit'      // the hub refused the approval: the plan has no room (copy in `reason`)
  | 'cancelled';

export class CeremonyError extends Error {
  readonly kind: CeremonyFailure;
  /**
   * hub_refused: the hub's reason (recovery_required, rate_limited, paused, ...).
   * approval_failed: a short reason code or this app's own message ('' when unknown).
   * plan_limit: the plan-limit sentence (planLimitMessage).
   */
  readonly reason: string;
  constructor(kind: CeremonyFailure, message: string, reason = '') {
    super(message);
    this.name = 'CeremonyError';
    this.kind = kind;
    this.reason = reason;
  }
}

/** User-facing copy for each failure (plan §3.2). Never carries Worker or hub text. */
export const CEREMONY_FAILURE_COPY: Record<Exclude<CeremonyFailure, 'hub_refused'>, { title: string; body: string }> = {
  busy: { title: 'A previous attempt is still stopping', body: 'Wait a minute, then turn the cloud bridge on again.' },
  expired: { title: 'This attempt expired', body: 'Start again.' },
  bad_request: { title: 'Something went wrong', body: 'Start again.' },
  service_failed: { title: 'Your cloud bridge service failed', body: 'Try again later.' },
  unreachable: {
    title: 'Could not reach your cloud bridge service',
    body: 'Check your connection and try again. If this keeps happening, the service may not allow this site.',
  },
  no_worker: { title: 'Cloud bridges are not available in this app', body: 'This build of the app has no cloud bridge service.' },
  approval_failed: { title: 'This device could not approve your cloud bridge', body: 'Start again. If it keeps failing, unlock your vault on this device first.' },
  plan_limit: { title: 'Your plan has no room for the cloud bridge', body: 'Remove a bridge you no longer use, or upgrade in Settings › Account.' },
  cancelled: { title: 'Cancelled', body: 'Your cloud bridge was not turned on, and nothing is left running.' },
};

/** The hub's Enable refusals (service/remote_bridge/enable.odin, admission) and their copy. */
export const HUB_REFUSAL_COPY: Record<string, { title: string; body: string }> = {
  recovery_required: { title: 'Add a recovery key first', body: 'A cloud bridge needs a recovery key on your account. Add one in Settings › Devices.' },
  already_enabled: { title: 'Your cloud bridge is already on', body: 'Reload to see its status.' },
  not_configured: { title: 'Cloud bridges are not set up on this hub', body: "The hub's operator has not connected a cloud bridge service." },
  rate_limited: { title: 'Too many attempts', body: 'Try again in an hour.' },
  paused: { title: 'Cloud bridges are paused on this hub', body: 'Try again later.' },
  limit_reached: { title: "You have used this month's hours", body: 'Your cloud bridge can start again next month.' },
  plan_required: { title: 'The cloud bridge is part of the Hobbyist plan', body: 'Upgrade in Settings › Account to turn it on.' },
  worker_unavailable: { title: 'Could not reach your cloud bridge service', body: 'Try again.' },
  enrolment_in_progress: { title: 'Another tab is setting up your cloud bridge', body: 'Finish there, or wait for it to expire.' },
};

export function hubRefusalCopy(reason: string): { title: string; body: string } {
  return HUB_REFUSAL_COPY[reason] ?? { title: 'Your hub refused to turn on the cloud bridge', body: 'Try again.' };
}

/** The panel's copy for a failed ceremony, with the reason where the failure has one. */
export function ceremonyFailureCopy(err: CeremonyError): { title: string; body: string } {
  if (err.kind === 'hub_refused') return hubRefusalCopy(err.reason);
  const base = CEREMONY_FAILURE_COPY[err.kind];
  if (err.kind === 'plan_limit' && err.reason) return { ...base, body: err.reason };
  if (err.kind === 'approval_failed' && err.reason) return { ...base, body: `${base.body} Reason: ${err.reason}` };
  return base;
}

// A hub reason code (snake_case), safe to show verbatim.
const REASON_CODE = /^[a-z][a-z0-9_.:-]{0,63}$/;

/**
 * Why the device approval failed, as the panel may show it. Hub errors (they carry an
 * HTTP status) give only their reason code or status, never their free text; an Error
 * without a status is this app's own sentence (e.g. "did not ask for approval in time").
 */
export function approvalFailureReason(err: unknown): string {
  const code = hubReason(err) || String((err as { code?: unknown } | null)?.code ?? '');
  if (REASON_CODE.test(code)) return code;
  const status = (err as { status?: unknown } | null)?.status;
  if (typeof status === 'number') return `HTTP ${status}`;
  if (err instanceof Error && err.message) return err.message.replace(/\s+/g, ' ').trim().slice(0, 200);
  return '';
}

/** Map an HTTP answer of POST /v1/enrol (status null = the request never got an answer). */
export function classifyWorkerAnswer(status: number | null, body: unknown): WorkerAnswer {
  const error = (body && typeof body === 'object' ? (body as { error?: unknown }).error : undefined);
  if (status === null) return 'unreachable';
  if (status === 200) return (body as { accepted?: unknown } | null)?.accepted === true ? 'accepted' : 'internal';
  if (status === 409 && error === 'container_active') return 'container_active';
  // A used ticket is as dead as an expired one: start again.
  if (status === 401 || (status === 409 && error === 'ticket_used')) return 'invalid_ticket';
  if (status === 400) return 'bad_request';
  // The Worker answers 403 to an origin outside UI_ORIGINS. A browser never sees it
  // (the CORS check fails first, as a network error); both mean the same thing here.
  if (status === 403) return 'unreachable';
  return 'internal';
}

export interface WorkerEnrolBody {
  ticket: string;
  code: string;
  pair_salt: string;
}

export type WorkerEnrolResult = { status: number | null; body: unknown };

/**
 * POST <workerOrigin>/v1/enrol. A cross-origin request with no credentials: the Worker
 * allows only the pinned UI origins (CORS). A network failure (a CORS refusal looks the
 * same) answers status null. Never logs the body.
 */
export async function postWorkerEnrol(workerOrigin: string, body: WorkerEnrolBody, signal?: AbortSignal, fetchImpl: typeof fetch = fetch): Promise<WorkerEnrolResult> {
  let res: Response;
  try {
    res = await fetchImpl(`${workerOrigin}/v1/enrol`, {
      method: 'POST',
      mode: 'cors',
      credentials: 'omit',
      cache: 'no-store',
      referrerPolicy: 'no-referrer',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
      signal,
    });
  } catch (err) {
    signal?.throwIfAborted();
    return { status: null, body: null };
  }
  let parsed: unknown = null;
  try { parsed = await res.json(); } catch { /* not JSON */ }
  return { status: res.status, body: parsed };
}

export interface EnableAnswer {
  ticket: string;
  nonce: string;
  attachBridgeId: string;
}

export type CeremonyStep = 'ticket' | 'starting' | 'approving' | 'done';

export interface CeremonyDeps {
  /** From the build (REMOTE_WORKER_ORIGIN); never from a hub answer. */
  workerOrigin: string;
  /** The hub origin the bridge dials, bound into the pairing keys. */
  hubOrigin: string;
  label: string;
  /** POST /remote-bridge/enable (destroys any container first, mints the ticket). */
  enable(): Promise<EnableAnswer>;
  /** Ends the ceremony on the hub: clears the marker and destroys the container. */
  cancel(): Promise<unknown>;
  drawPairing(hubOrigin: string): Promise<RemoteBridgePairing>;
  /** Defaults to postWorkerEnrol. */
  postEnrol?(workerOrigin: string, body: WorkerEnrolBody, signal?: AbortSignal): Promise<WorkerEnrolResult>;
  /** The device approval (approveRemoteBridgeEnrollment in production). */
  approve(pairing: RemoteBridgePairing, label: string, target: RemoteBridgeTarget, signal?: AbortSignal): Promise<{ bridgeId: string; deviceId: string }>;
  onStep?(step: CeremonyStep): void;
  signal?: AbortSignal;
}

function hubReason(err: unknown): string {
  const e = err as { errorCause?: unknown; details?: { reason?: unknown }; code?: unknown } | null;
  if (typeof e?.details?.reason === 'string' && e.details.reason) return e.details.reason;
  if (typeof e?.errorCause === 'string' && e.errorCause) return e.errorCause;
  return '';
}

const aborted = (signal?: AbortSignal) => signal?.aborted === true;

/**
 * Runs the ceremony; resolves with the approved bridge, or rejects with a CeremonyError.
 * At most two tickets: one automatic retry after 409 container_active (the second
 * Enable destroys the stuck container) or 500 internal.
 */
export async function runEnableCeremony(deps: CeremonyDeps): Promise<{ bridgeId: string; deviceId: string }> {
  const { signal } = deps;
  const post = deps.postEnrol ?? ((origin, body, s) => postWorkerEnrol(origin, body, s));
  if (!deps.workerOrigin) throw new CeremonyError('no_worker', CEREMONY_FAILURE_COPY.no_worker.title);
  let minted = false;
  try {
    for (let attempt = 0; ; attempt += 1) {
      signal?.throwIfAborted();
      deps.onStep?.('ticket');
      let answer: EnableAnswer;
      try {
        answer = await deps.enable();
      } catch (err) {
        signal?.throwIfAborted();
        const reason = hubReason(err);
        throw new CeremonyError('hub_refused', hubRefusalCopy(reason).title, reason);
      }
      minted = true;
      signal?.throwIfAborted();
      // A fresh S for every ticket: S is used for one start at most.
      const pairing = await deps.drawPairing(deps.hubOrigin);
      deps.onStep?.('starting');
      const res = await post(deps.workerOrigin, { ticket: answer.ticket, code: pairing.code, pair_salt: pairing.pairSalt }, signal);
      const kind = classifyWorkerAnswer(res.status, res.body);
      if (kind === 'accepted') {
        deps.onStep?.('approving');
        let outcome: { bridgeId: string; deviceId: string };
        try {
          outcome = await deps.approve(pairing, deps.label, { targetBridgeId: answer.attachBridgeId, enrolNonce: answer.nonce }, signal);
        } catch (err) {
          signal?.throwIfAborted();
          if (hubReason(err) === 'enrolment_not_current') throw new CeremonyError('expired', CEREMONY_FAILURE_COPY.expired.title);
          if (isPlanLimitError(err)) throw new CeremonyError('plan_limit', CEREMONY_FAILURE_COPY.plan_limit.title, planLimitMessage(planLimitDetails(err)));
          console.warn('[cloud bridge] the device approval failed:', err);
          throw new CeremonyError('approval_failed', CEREMONY_FAILURE_COPY.approval_failed.title, approvalFailureReason(err));
        }
        deps.onStep?.('done');
        return outcome;
      }
      if (kind === 'bad_request') console.warn('[cloud bridge] the cloud bridge service refused the enrolment request (400)');
      if ((kind === 'container_active' || kind === 'internal') && attempt === 0) continue;
      const failure: CeremonyFailure = kind === 'container_active' ? 'busy' : kind === 'invalid_ticket' ? 'expired'
        : kind === 'bad_request' ? 'bad_request' : kind === 'unreachable' ? 'unreachable' : 'service_failed';
      throw new CeremonyError(failure, CEREMONY_FAILURE_COPY[failure].title);
    }
  } catch (err) {
    // Whatever the Worker may have started is destroyed by the hub; nothing to wait for.
    if (minted) await deps.cancel().catch(() => undefined);
    if (aborted(signal)) throw new CeremonyError('cancelled', CEREMONY_FAILURE_COPY.cancelled.title);
    if (err instanceof CeremonyError) throw err;
    throw new CeremonyError('bad_request', CEREMONY_FAILURE_COPY.bad_request.title);
  }
}
