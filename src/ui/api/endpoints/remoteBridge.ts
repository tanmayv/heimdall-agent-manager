// Settings > Cloud bridge (C6.2; plan docs/plans/c6-settings-onboarding-increments.md
// §3.1). The hub routes of the owner's cloud ("remote") bridge, C6.1
// (src/hub/transport/http/remote_bridge_handlers.odin). Every route acts on the signed-in
// owner's own record; none takes an owner or bridge id.
//
//   GET    /api/v1/remote-bridge                      -> RemoteBridgeStatus
//   POST   /api/v1/remote-bridge/enable               -> RemoteBridgeEnableAnswer
//   POST   /api/v1/remote-bridge/wake                 -> RemoteBridgeWakeAnswer
//   POST   /api/v1/remote-bridge/disable              -> RemoteBridgeStatus
//   PUT    /api/v1/remote-bridge/provider-credential  {provider, kind, aad, envelope}
//   DELETE /api/v1/remote-bridge/provider-credential  -> {deleted}
//
// Nothing here ever carries the pairing code S (it goes only to the Worker, from
// utils/remoteBridgeCeremony.ts) or a plaintext Claude credential (only its sealed
// envelope, utils/remoteBridgeCredential.ts).

import { cookieJsonFetch, cookieMutation } from '../cookieFetch';

export type RemoteBridgeState = 'disabled' | 'sleeping' | 'starting' | 'connected' | 'draining' | 'needs_reenroll';

export type ProviderCredentialKind = 'api_key' | 'oauth_token';

export interface RemoteBridgeStatus {
  state: RemoteBridgeState;
  /** A failed start's fixed kind (unavailable, refused, rejected, start_timeout); '' otherwise. */
  failureKind: string;
  bridgeId: string;
  label: string;
  /** The hub has a Worker URL, key and ticket key. */
  workerConfigured: boolean;
  credential: { kind: ProviderCredentialKind; updatedAt: string } | null;
  /** REQ-CLD-13: an approved recovery key wrapped at the current epoch. */
  recoveryOk: boolean;
  /** Disabled, but the Worker has not confirmed the container is gone. */
  destroyPending: boolean;
  enrolment: { pending: boolean; expiresAt: string } | null;
  /** The owner's plan includes the cloud bridge (Hobbyist). Older hubs: true. */
  planAllowed: boolean;
}

/** The hub's Enable answer. `ticket` is a one-use bearer credential: never logged or shown. */
export interface RemoteBridgeEnableAnswer {
  ticket: string;
  nonce: string;
  bridgeSlot: string;
  /** The record's bridge ('' for a first enrolment): the approval attaches to it. */
  attachBridgeId: string;
  expiresAt: string;
}

const STATES: readonly RemoteBridgeState[] = ['disabled', 'sleeping', 'starting', 'connected', 'draining', 'needs_reenroll'];

const str = (v: unknown) => (typeof v === 'string' ? v : '');

export function normalizeRemoteBridgeStatus(raw: any): RemoteBridgeStatus {
  const state = STATES.includes(raw?.state) ? raw.state as RemoteBridgeState : 'disabled';
  const kind = raw?.credential?.kind;
  return {
    state,
    failureKind: str(raw?.failure_kind),
    bridgeId: str(raw?.bridge_id),
    label: str(raw?.label),
    workerConfigured: raw?.worker_configured === true,
    credential: kind === 'api_key' || kind === 'oauth_token' ? { kind, updatedAt: str(raw.credential.updated_at) } : null,
    recoveryOk: raw?.recovery_ok === true,
    destroyPending: raw?.destroy_pending === true,
    enrolment: raw?.enrolment && typeof raw.enrolment === 'object'
      ? { pending: raw.enrolment.pending === true, expiresAt: str(raw.enrolment.expires_at) } : null,
    planAllowed: raw?.plan_allowed !== false,
  };
}

export async function fetchRemoteBridgeStatus(): Promise<RemoteBridgeStatus> {
  return normalizeRemoteBridgeStatus(await cookieJsonFetch('/remote-bridge'));
}

/** Destroys any container of the owner, then mints the enrol ticket (refusals: ApiError, cause = reason). */
export async function enableRemoteBridge(): Promise<RemoteBridgeEnableAnswer> {
  const d = await cookieMutation('/remote-bridge/enable', 'POST', {});
  return { ticket: str(d?.ticket), nonce: str(d?.nonce), bridgeSlot: str(d?.bridge_slot), attachBridgeId: str(d?.attach_bridge_id), expiresAt: str(d?.expires_at) };
}

/** What a wake answered: the start status name and, for start_failed, its failure kind. */
export interface RemoteBridgeWakeAnswer {
  /** off | reenroll | not_configured | draining | ready | starting | start_failed */
  status: string;
  failure: string;
}

/**
 * An automatic wake for work that needs the cloud bridge (palette recall, P-cloud4 RC3).
 * Not the owner's Start button: the hub retries a failed start only after its backoff
 * and never clears a hold, so a held bridge is an ApiError (409, cause = the hold).
 */
export async function wakeRemoteBridge(): Promise<RemoteBridgeWakeAnswer> {
  const d = await cookieMutation('/remote-bridge/wake', 'POST', {});
  return { status: str(d?.status), failure: str(d?.failure) };
}

/** Turns the cloud bridge off (also ends an Enable ceremony in progress: marker cleared, container destroyed). */
export async function disableRemoteBridge(): Promise<RemoteBridgeStatus> {
  return normalizeRemoteBridgeStatus(await cookieMutation('/remote-bridge/disable', 'POST', {}));
}

export interface ProviderCredentialPut {
  provider: 'claude';
  kind: ProviderCredentialKind;
  /** heimdall-provider-credential-v1|<owner>|claude|<kind>: the hub checks it names this owner. */
  aad: string;
  /** The sealed v2 vault token; the hub stores only this. */
  envelope: string;
}

export async function putProviderCredential(body: ProviderCredentialPut): Promise<{ kind: ProviderCredentialKind; updatedAt: string }> {
  const d = await cookieMutation('/remote-bridge/provider-credential', 'PUT', body);
  return { kind: d?.kind === 'oauth_token' ? 'oauth_token' : 'api_key', updatedAt: str(d?.updated_at) };
}

export async function deleteProviderCredential(): Promise<boolean> {
  const d = await cookieMutation('/remote-bridge/provider-credential', 'DELETE');
  return d?.deleted === true;
}
