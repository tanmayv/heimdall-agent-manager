import { isBridgeConnected } from './bridgeConnected.ts';
import { apiUrl, ApiError } from '../api/cookieFetch';
import { readBridgeRows } from '../api/endpoints/bridgeSupport';
import { wakeRemoteBridge } from '../api/endpoints/remoteBridge';
import {
  getActiveTaskChainSearchKey,
  getActiveVaultKey,
  waitForActiveTaskChainSearchKey,
} from '../store/vaultSlice';
import {
  TASK_CHAIN_SEARCH_KEY_DOMAIN,
  type TaskChainSearchKey,
} from './taskChainSearchKey';
import { decodeBase64Strict } from './vaultCrypto';

const DOMAIN = TASK_CHAIN_SEARCH_KEY_DOMAIN;
const PREFIX = 'search:v2:e';
const ENVELOPE_RE = /^search:v2:e([1-9][0-9]{0,9}):([A-Za-z0-9+/]+={0,2})$/;
const HEDGE_DELAY_MS = 250;
const DEADLINE_MS = 5000;
const MAX_LIMIT = 50;

export type TaskChainSearchHit = {
  chain_id: string;
  project_id: string;
  status: string;
  updated_at: string;
  title: string;
  description: string;
};

export type TaskChainSearchResponse = {
  request_id: string;
  bridge_id: string;
  indexed_revision: number;
  stale: boolean;
  hits: TaskChainSearchHit[];
};

export function taskChainSearchErrorMessage(error: unknown): string {
  const code = String((error as any)?.code || '');
  switch (code) {
    case 'bridge_offline': return 'No bridge is online, so task-chain search can’t run.';
    case 'bridge_vault_locked': return 'Your bridge is online, but its vault is locked. Unlock it to search task chains.';
    case 'vault_locked': return "This device's vault keys are not installed; task-chain search is unavailable.";
    case 'search_key_unavailable': return 'The task-chain search key is not ready on this device yet; try again shortly.';
    case 'search_not_ready': return 'The task-chain index on your bridge is still building; try again shortly.';
    case 'search_index_error': return 'The task-chain index on your bridge failed to build; see the bridge’s log.';
    case 'search_stale': return 'Bridge search results may be stale.';
    case 'deadline_exceeded':
    case 'bridge_timeout': return 'Bridge search timed out.';
    case 'invalid_envelope': return 'The encrypted search response was rejected.';
    case 'query_too_short': return 'Enter at least two characters.';
    case 'limit_exceeded': return 'The search result limit is invalid.';
    default: return 'Bridge search unavailable; showing loaded chains.';
  }
}

type SearchBridge = {
  bridge_id?: string; id?: string; status?: string; runtime_status?: string; runtime_connected?: boolean; vault_status?: string;
  task_chain_search_ready?: boolean; recall_ready?: boolean; task_chain_search_last_error?: string;
};

import { isValidAadId } from './vaultKeyring';

const utf8 = new TextEncoder();
const text = new TextDecoder();

function bytesToBase64(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary);
}

export { deriveTaskChainSearchKey } from './taskChainSearchKey';

/** AAD for one search RPC direction; the epoch is bound as the trailing `|e<epoch>`. */
export function taskChainSearchAad(ownerId: string, bridgeId: string, requestId: string, direction: 'request' | 'response', expiresAtMs: number, epoch: number): Uint8Array {
  // Mirror of lib/vault search_aad: fail closed on any id outside the statement grammar.
  for (const id of [ownerId, bridgeId, requestId]) {
    if (!isValidAadId(id)) throw new Error('Invalid task-chain search AAD component');
  }
  if (direction !== 'request' && direction !== 'response') throw new Error('Invalid task-chain search direction');
  if (!Number.isInteger(epoch) || epoch < 1 || epoch > 0xffffffff) throw new Error('Invalid task-chain search epoch');
  return utf8.encode(`${DOMAIN}|${ownerId}|${bridgeId}|${requestId}|${direction}|${expiresAtMs}|e${epoch}`);
}

/** Seal a search RPC body: `search:v2:e<epoch>:<b64(nonce|tag|ct)>`. */
export async function sealTaskChainSearch(
  plaintext: unknown,
  key: TaskChainSearchKey,
  associatedData: Uint8Array,
  nonce = crypto.getRandomValues(new Uint8Array(12)),
): Promise<string> {
  const body = typeof plaintext === 'string' ? plaintext : JSON.stringify(plaintext);
  const combined = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce as unknown as BufferSource, additionalData: associatedData as unknown as BufferSource, tagLength: 128 }, key.key, utf8.encode(body) as unknown as BufferSource));
  const ciphertext = combined.subarray(0, combined.length - 16);
  const tag = combined.subarray(combined.length - 16);
  const wire = new Uint8Array(28 + ciphertext.length);
  wire.set(nonce, 0); wire.set(tag, 12); wire.set(ciphertext, 28);
  return `${PREFIX}${key.epoch}:${bytesToBase64(wire)}`;
}

/** Open a search RPC envelope; only an envelope under `key.epoch` is accepted. */
export async function openTaskChainSearch<T>(envelope: string, key: TaskChainSearchKey, associatedData: Uint8Array): Promise<T> {
  const m = ENVELOPE_RE.exec(String(envelope || ''));
  if (!m || Number(m[1]) !== key.epoch) throw new ApiError('Invalid encrypted search response', 400, 'invalid_envelope');
  let wire: Uint8Array;
  try { wire = decodeBase64Strict(m[2]); } catch { throw new ApiError('Invalid encrypted search response', 400, 'invalid_envelope'); }
  if (wire.length < 28) throw new ApiError('Invalid encrypted search response', 400, 'invalid_envelope');
  const combined = new Uint8Array(wire.length - 12);
  combined.set(wire.subarray(28), 0); combined.set(wire.subarray(12, 28), wire.length - 28);
  try {
    const plain = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: wire.subarray(0, 12) as unknown as BufferSource, additionalData: associatedData as unknown as BufferSource, tagLength: 128 }, key.key, combined as unknown as BufferSource);
    return JSON.parse(text.decode(plain)) as T;
  } catch {
    throw new ApiError('Invalid encrypted search response', 400, 'invalid_envelope');
  }
}

export async function firstValidWithSingleHedge<T>(
  primary: () => Promise<T>,
  backup: (() => Promise<T>) | undefined,
  hedgeDelayMs: number,
  deadlineMs: number,
): Promise<T> {
  let hedgeTimer: ReturnType<typeof setTimeout> | undefined;
  let deadlineTimer: ReturnType<typeof setTimeout> | undefined;
  const attempts: Promise<T>[] = [primary()];
  if (backup) attempts.push(new Promise((resolve, reject) => {
    hedgeTimer = setTimeout(() => backup().then(resolve, reject), hedgeDelayMs);
  }));
  const deadline = new Promise<T>((_, reject) => {
    deadlineTimer = setTimeout(() => reject(new ApiError('Search deadline exceeded', 504, 'deadline_exceeded')), deadlineMs);
  });
  try {
    return await Promise.race([Promise.any(attempts), deadline]);
  } catch (error) {
    throw error instanceof AggregateError ? (error.errors.at(-1) || error) : error;
  } finally {
    if (hedgeTimer) clearTimeout(hedgeTimer);
    if (deadlineTimer) clearTimeout(deadlineTimer);
  }
}

async function relayOne(
  bridgeId: string,
  ownerId: string,
  requestId: string,
  expiresAtMs: number,
  query: string,
  projectId: string,
  status: string,
  limit: number,
  key: TaskChainSearchKey,
  signal: AbortSignal,
): Promise<TaskChainSearchResponse> {
  return relaySealed<TaskChainSearchResponse>(bridgeId, ownerId, requestId, expiresAtMs,
    { request_id: requestId, query, project_id: projectId, status, limit }, key, signal);
}

/** One Hub-blind round trip: the Hub forwards the sealed request and reply without reading them. */
async function relaySealed<T extends { request_id: string; bridge_id: string }>(
  bridgeId: string,
  ownerId: string,
  requestId: string,
  expiresAtMs: number,
  payload: Record<string, unknown>,
  key: TaskChainSearchKey,
  signal: AbortSignal,
): Promise<T> {
  const envelope = await sealTaskChainSearch(
    payload,
    key,
    taskChainSearchAad(ownerId, bridgeId, requestId, 'request', expiresAtMs, key.epoch),
  );
  const response = await fetch(apiUrl('/task-chains/search/relay'), {
    method: 'POST', credentials: 'include', signal,
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ bridge_id: bridgeId, request_id: requestId, expires_at_ms: expiresAtMs, envelope }),
  });
  const body = await response.json().catch(() => ({}));
  if (!response.ok) throw new ApiError(String(body?.error?.message || 'Search relay failed'), response.status, body?.error?.code);
  const result = body?.data ?? body;
  if (!result?.ok) throw new ApiError(String(result?.error?.message || result?.error?.cause || 'Search failed'), 409, result?.error?.cause);
  const opened = await openTaskChainSearch<T>(result.envelope, key, taskChainSearchAad(ownerId, bridgeId, requestId, 'response', expiresAtMs, key.epoch));
  if (opened.request_id !== requestId || opened.bridge_id !== bridgeId) throw new ApiError('Mismatched encrypted search response', 400, 'invalid_envelope');
  return opened;
}

async function activeSearchKey(): Promise<TaskChainSearchKey> {
  let key = getActiveTaskChainSearchKey();
  if (!key) {
    try {
      key = await waitForActiveTaskChainSearchKey();
    } catch {
      key = null;
    }
  }
  if (!key) {
    if (!getActiveVaultKey()) throw new ApiError('Vault key unavailable', 423, 'vault_locked');
    throw new ApiError('Task-chain search key unavailable', 423, 'search_key_unavailable');
  }
  return key;
}

export type RecallCitationRow = {
  seq: number;
  at_ms: number;
  kind: 'shown' | 'cited';
  self_found: boolean;
  surface: 'message' | 'task';
  subject_id: string;
  conversation_id: string;
  task_id: string;
  item_id: string;
  /**
   * Empty when the bridge vault is locked or the item is no longer indexed.
   * For a message, the start of its body.
   */
  title: string;
  /** For a message item, the conversation that holds it; empty when unknown. Older bridges omit it. */
  item_conversation_id?: string;
};

export type RecallCitationsResponse = {
  op: 'recall_citations';
  request_id: string;
  bridge_id: string;
  titles_available: boolean;
  rows: RecallCitationRow[];
  /** Cursor for the next incremental read. */
  next_after: number;
  has_more: boolean;
};

export const RECALL_CITATIONS_MAX_LIMIT = 200;

/**
 * Recall rows (what was shown, what was cited) for one conversation or task,
 * after `after`, from the bridge that holds them (REQ-CITE-4). Rides the
 * task-chain search envelope, so the Hub never sees item ids or titles.
 */
export async function fetchRecallCitationsEncrypted(
  bridgeId: string,
  ownerId: string,
  scope: { conversationId: string } | { taskId: string },
  after = 0,
  limit = 100,
  signal?: AbortSignal,
): Promise<RecallCitationsResponse> {
  if (!bridgeId) throw new ApiError('No bridge holds this recall data', 409, 'bridge_offline');
  if (limit < 1 || limit > RECALL_CITATIONS_MAX_LIMIT) throw new ApiError('Recall limit exceeded', 400, 'limit_exceeded');
  const key = await activeSearchKey();
  const requestId = crypto.randomUUID();
  const expiresAtMs = Date.now() + DEADLINE_MS;
  const controller = new AbortController();
  const abort = () => controller.abort();
  signal?.addEventListener('abort', abort, { once: true });
  const timer = setTimeout(abort, DEADLINE_MS);
  try {
    const payload: Record<string, unknown> = {
      op: 'recall_citations', request_id: requestId, after: Math.max(0, Math.floor(after)), limit,
      ...('conversationId' in scope ? { conversation_id: scope.conversationId } : { task_id: scope.taskId }),
    };
    return await relaySealed<RecallCitationsResponse>(bridgeId, ownerId, requestId, expiresAtMs, payload, key, controller.signal);
  } catch (error) {
    if (controller.signal.aborted && !signal?.aborted) throw new ApiError('Recall read timed out', 504, 'deadline_exceeded');
    throw error;
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener('abort', abort);
  }
}

/** What a sealed relay asks a bridge for: recall, or task-chain (title) search. */
export type SearchBridgePurpose = 'recall' | 'chain_search';

/**
 * Why no bridge can serve a purpose (REQ-SR-5), most fundamental first:
 *  - `bridge_offline`: no bridge is connected at all;
 *  - `bridge_vault_locked`: a bridge is connected, but none has an unlocked vault;
 *  - `search_not_ready`: an unlocked bridge is connected, its index is still building;
 *  - `search_index_error`: chain search only; the index failed to build on every
 *    unlocked bridge (`task_chain_search_last_error`).
 */
export type SearchBridgeUnavailable = 'bridge_offline' | 'bridge_vault_locked' | 'search_not_ready' | 'search_index_error';

export type SearchBridgeSelection = { candidates: SearchBridge[]; reason: SearchBridgeUnavailable | '' };

function isUnlocked(bridge: SearchBridge): boolean {
  return String(bridge.vault_status || '').toLowerCase() === 'unlocked';
}

/**
 * Up to two connected, unlocked bridges that can serve `purpose` (REQ-SR-4), or
 * the reason there is none.
 *
 * Recall uses `recall_ready`, never `task_chain_search_ready`: the two indexes are
 * built separately, and recall works while the chain index is still failing (the
 * 2026-12-19 incident). A bridge that does not report `recall_ready` (an older
 * build) still qualifies; it answers `search_not_ready` itself when it cannot
 * recall, and reporting bridges are tried first. Chain search keeps
 * `task_chain_search_ready`.
 */
export function selectSearchBridges(bridges: SearchBridge[], purpose: SearchBridgePurpose): SearchBridgeSelection {
  const connected = bridges.filter((bridge) => isBridgeConnected(bridge) && Boolean(bridge.bridge_id || bridge.id));
  if (!connected.length) return { candidates: [], reason: 'bridge_offline' };
  const unlocked = connected.filter(isUnlocked);
  if (!unlocked.length) return { candidates: [], reason: 'bridge_vault_locked' };
  if (purpose === 'recall') {
    const reported = unlocked.filter((bridge) => bridge.recall_ready === true);
    const legacy = unlocked.filter((bridge) => typeof bridge.recall_ready !== 'boolean');
    const candidates = [...reported, ...legacy].slice(0, 2);
    return { candidates, reason: candidates.length ? '' : 'search_not_ready' };
  }
  const candidates = unlocked.filter((bridge) => bridge.task_chain_search_ready === true).slice(0, 2);
  if (candidates.length) return { candidates, reason: '' };
  const failed = unlocked.some((bridge) => String(bridge.task_chain_search_last_error || '') !== '');
  return { candidates: [], reason: failed ? 'search_index_error' : 'search_not_ready' };
}

/** Plain words for each SearchBridgeUnavailable reason, used in the thrown ApiError. */
const UNAVAILABLE_TEXT: Record<SearchBridgeUnavailable, string> = {
  bridge_offline: 'No bridge is online',
  bridge_vault_locked: 'No bridge with an unlocked vault is online',
  search_not_ready: 'The search index on your bridge is still building',
  search_index_error: 'The search index on your bridge failed to build',
};

/**
 * The bridges for `purpose` from the shared bridge-list cache: a search must not
 * cost a GET /bridges each time, and WebSocket bridge events keep the rows current.
 * Only when the cache offers no candidate is the list re-read, so a stale cache
 * cannot report a bridge as unavailable. Throws an ApiError with the reason code.
 */
async function requireSearchBridges(purpose: SearchBridgePurpose): Promise<SearchBridge[]> {
  let selection = selectSearchBridges(await readBridgeRows(), purpose);
  if (!selection.candidates.length) selection = selectSearchBridges(await readBridgeRows({ fresh: true }), purpose);
  if (selection.candidates.length) return selection.candidates;
  const reason = selection.reason || 'bridge_offline';
  throw new ApiError(UNAVAILABLE_TEXT[reason], 409, reason);
}

export async function searchTaskChainsEncrypted(
  query: string,
  ownerId: string,
  options: { projectId?: string; status?: string; limit?: number } = {},
): Promise<TaskChainSearchResponse> {
  const trimmed = query.trim();
  if (trimmed.length < 2) throw new ApiError('Enter at least two characters', 400, 'query_too_short');
  const limit = options.limit ?? 20;
  if (limit < 1 || limit > MAX_LIMIT) throw new ApiError('Search limit exceeded', 400, 'limit_exceeded');
  const key = await activeSearchKey();
  const candidates = await requireSearchBridges('chain_search');

  const requestId = crypto.randomUUID();
  const expiresAtMs = Date.now() + DEADLINE_MS;
  const controllers = candidates.map(() => new AbortController());
  const attempt = (index: number) => relayOne(
    String(candidates[index].bridge_id || candidates[index].id), ownerId, requestId, expiresAtMs,
    trimmed, options.projectId || '', options.status || '', limit, key, controllers[index].signal,
  );
  try {
    return await firstValidWithSingleHedge(
      () => attempt(0),
      candidates.length > 1 ? () => attempt(1) : undefined,
      HEDGE_DELAY_MS,
      DEADLINE_MS,
    );
  } finally {
    controllers.forEach((controller) => controller.abort());
  }
}

/** One recalled item, as `Agent_Recall_Item` in src/contracts/agent_recall.odin. */
export type PaletteRecallItem = {
  source: {
    kind: string;
    id: string;
    project_id: string;
    chain_id: string;
    task_id: string;
    updated_at: string;
    /** Set for a message: the conversation that opens it. */
    conversation_id?: string;
  };
  title: string;
  excerpt: string;
  score: number;
};

/** `Agent_Recall_Bundle`: mode is `lexical` or `hybrid`. */
export type PaletteRecallBundle = {
  items: PaletteRecallItem[];
  warnings: string[];
  mode: string;
  model_fingerprint: string;
  token_budget: number;
  estimated_tokens: number;
};

export type PaletteRecallResponse = {
  op: 'recall';
  request_id: string;
  bridge_id: string;
  bundle: PaletteRecallBundle;
};

export const PALETTE_RECALL_MAX_LIMIT = 20;

/** At most one wake request per this long, however much the user types (type-ahead). */
export const RECALL_WAKE_THROTTLE_MS = 60_000;
/** How long a palette recall waits for a waking cloud bridge before giving up. */
export const RECALL_WAKE_WAIT_MS = 60_000;
const RECALL_WAKE_POLL_MS = 2_000;
/**
 * A hold on the owner's cloud bridge (shared rules §2) as the palette's error code, so
 * recall shows the hold's fixed copy instead of "no bridge online".
 */
export const RECALL_HOLD_CODES: Record<string, string> = {
  user_stop: 'cloud_bridge_stopped',
  limit_reached: 'cloud_bridge_limit_reached',
  paused: 'cloud_bridge_paused',
  plan_required: 'cloud_bridge_plan_required',
};
// The last wake, per owner: an account switch never inherits another owner's answer.
let lastRecallWake: { owner: string; at: number; status: string; hold: string } = { owner: '', at: -Infinity, status: '', hold: '' };

/** For tests: forget the last wake. */
export function resetRecallWakeForTests(): void { lastRecallWake = { owner: '', at: -Infinity, status: '', hold: '' }; }

/**
 * No search Bridge is online: if the owner has a cloud bridge that can be woken, wake it
 * (P-cloud4 RC3, REQ-CLD-19/20) and wait, once, for it to come online and unlocked with
 * search ready. The wake goes through the hub's admission and default retry, so a held
 * or failed cloud bridge is never started from here. A hold answers its own code (see
 * RECALL_HOLD_CODES); a failed, off or absent cloud bridge answers bridge_offline as
 * before. A recent wake for the same owner is not repeated; its answer is reused.
 * The wake request carries no query or other recall data.
 */
async function wakeCloudBridgeForRecall(ownerId: string, signal?: AbortSignal, onWaking?: () => void): Promise<SearchBridge[]> {
  if (lastRecallWake.owner !== ownerId || Date.now() - lastRecallWake.at >= RECALL_WAKE_THROTTLE_MS) {
    lastRecallWake = { owner: ownerId, at: Date.now(), status: '', hold: '' };
    try {
      lastRecallWake.status = (await wakeRemoteBridge()).status;
    } catch (error: any) {
      // A hold is a 409 whose cause is the admission reason; anything else (no cloud
      // bridges on this hub, the hub unreachable) reads as no bridge.
      const cause = String(error?.errorCause || '');
      if (error?.status === 409 && RECALL_HOLD_CODES[cause]) lastRecallWake.hold = cause;
    }
  }
  if (lastRecallWake.hold) throw new ApiError('Your cloud bridge is on hold', 409, RECALL_HOLD_CODES[lastRecallWake.hold], undefined, lastRecallWake.hold);
  if (lastRecallWake.status !== 'starting' && lastRecallWake.status !== 'ready') throw new ApiError('No unlocked search Bridge is online', 409, 'bridge_offline');
  onWaking?.();
  const deadline = Date.now() + RECALL_WAKE_WAIT_MS;
  while (Date.now() < deadline) {
    if (signal?.aborted) throw new ApiError('Recall cancelled', 499, 'cancelled');
    await new Promise<void>((resolve) => {
      const t = setTimeout(resolve, RECALL_WAKE_POLL_MS);
      signal?.addEventListener('abort', () => { clearTimeout(t); resolve(); }, { once: true });
    });
    if (signal?.aborted) throw new ApiError('Recall cancelled', 499, 'cancelled');
    const candidates = selectSearchBridges(await readBridgeRows({ fresh: true }), 'recall').candidates;
    if (candidates.length) return candidates;
  }
  throw new ApiError('The cloud bridge did not come online in time', 409, 'bridge_waking_timeout');
}

/**
 * Owner recall for the command palette (op `recall` on the sealed search relay).
 * Like task-chain search, the query and excerpts are sealed end to end, so the
 * Hub forwards them without reading them. Picks the first connected, unlocked,
 * recall-ready Bridge (selectSearchBridges) and fails over to a second.
 */
export async function recallEncrypted(
  query: string,
  ownerId: string,
  options: { scopes?: string; chainIds?: string; limit?: number; signal?: AbortSignal; onWaking?: () => void } = {},
): Promise<PaletteRecallResponse> {
  const trimmed = query.trim();
  if (trimmed.length < 2) throw new ApiError('Enter at least two characters', 400, 'query_too_short');
  const limit = options.limit ?? 10;
  if (limit < 1 || limit > PALETTE_RECALL_MAX_LIMIT) throw new ApiError('Recall limit exceeded', 400, 'limit_exceeded');
  const key = await activeSearchKey();
  let candidates: SearchBridge[];
  try {
    candidates = await requireSearchBridges('recall');
  } catch (error) {
    // No bridge connected at all: a sleeping cloud bridge may answer after a wake
    // (P-cloud4 RC3). Any other reason (locked, index not ready) is a bridge that
    // is online, so it is reported as is.
    if (!(error instanceof ApiError) || error.code !== 'bridge_offline') throw error;
    candidates = await wakeCloudBridgeForRecall(ownerId, options.signal, options.onWaking);
  }

  const requestId = crypto.randomUUID();
  const expiresAtMs = Date.now() + DEADLINE_MS;
  const controllers = candidates.map(() => new AbortController());
  const abortAll = () => controllers.forEach((controller) => controller.abort());
  options.signal?.addEventListener('abort', abortAll, { once: true });
  const payload: Record<string, unknown> = { op: 'recall', request_id: requestId, query: trimmed, limit };
  if (options.scopes) payload.scopes = options.scopes;
  if (options.chainIds) payload.chain_ids = options.chainIds;
  // Bridges asked and not answered yet. If the caller aborts, each is told to skip
  // this request if it is still queued, so a superseded recall never runs.
  const unanswered = new Set<string>();
  const attempt = (index: number) => {
    const bridgeId = String(candidates[index].bridge_id || candidates[index].id);
    unanswered.add(bridgeId);
    return relaySealed<PaletteRecallResponse>(bridgeId, ownerId, requestId, expiresAtMs, payload, key, controllers[index].signal)
      .finally(() => { if (!controllers[index].signal.aborted) unanswered.delete(bridgeId); });
  };
  const cancelUnanswered = () => { for (const bridgeId of unanswered) cancelRelay(bridgeId, requestId); unanswered.clear(); };
  options.signal?.addEventListener('abort', cancelUnanswered, { once: true });
  // No hedge: recall is slow, so a timed hedge would almost always fire and double
  // the bridge work. A second bridge is asked only after the first one fails.
  try {
    return await firstValidWithFailover(
      () => attempt(0),
      candidates.length > 1 ? () => attempt(1) : undefined,
      DEADLINE_MS,
      () => options.signal?.aborted === true,
    );
  } finally {
    abortAll();
    options.signal?.removeEventListener('abort', abortAll);
    options.signal?.removeEventListener('abort', cancelUnanswered);
  }
}

/**
 * Tell a bridge to skip a sealed relay request the caller gave up on. Carries only
 * the outer correlation (bridge and request id); fire-and-forget.
 */
export function cancelRelay(bridgeId: string, requestId: string): void {
  void fetch(apiUrl('/task-chains/search/relay/cancel'), {
    method: 'POST', credentials: 'include', keepalive: true,
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ bridge_id: bridgeId, request_id: requestId }),
  }).catch(() => undefined);
}

/** Primary first; the backup runs only if the primary fails, inside the same deadline. */
export async function firstValidWithFailover<T>(
  primary: () => Promise<T>,
  backup: (() => Promise<T>) | undefined,
  deadlineMs: number,
  cancelled: () => boolean = () => false,
): Promise<T> {
  let deadlineTimer: ReturnType<typeof setTimeout> | undefined;
  const deadline = new Promise<never>((_, reject) => {
    deadlineTimer = setTimeout(() => reject(new ApiError('Search deadline exceeded', 504, 'deadline_exceeded')), deadlineMs);
  });
  const chain = primary().catch((error) => {
    if (!backup || cancelled()) throw error;
    return backup();
  });
  try {
    return await Promise.race([chain, deadline]);
  } finally {
    if (deadlineTimer) clearTimeout(deadlineTimer);
  }
}
