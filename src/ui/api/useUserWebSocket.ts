import type { EventEnvelope } from './eventEnvelope';
import { ACCOUNT_MISMATCH_EVENT } from '../utils/expectedUser';
import { apiAbsoluteUrl } from './apiBase';
import { refreshMcpWorkerRegistration, setMcpWorkerEnabled } from '../services/mcpWorker';
import { authenticatedStreamUrl } from './userStreamUrl';
import { useEffect } from 'react';
import { useDispatch, useSelector } from 'react-redux';
import { handleUserWsEvent, resyncAfterReconnect } from './wsInvalidation';
import { heimdallApi } from './heimdallApi';
import {
  UserWsAuthError,
  MAX_CONSECUTIVE_FAILURES,
  STABLE_CONNECTION_MS,
  USER_WS_RESYNC_EVENT,
  UserWsStreamTracker,
  classifyClose,
  createResyncScheduler,
  probeUserAuth,
  reconnectDelayMs,
  retryHintMs,
  staleQueriesBefore,
  type AuthProbeResult,
  type UserWsResyncReason,
} from './userWsRecovery';
import {
  userWsConnecting,
  userWsConnected,
  userWsDisconnected,
  userWsError,
} from '../store/chatSlice';

// UI-14: the shell owns exactly ONE user WebSocket connection. It receives
// lightweight invalidation/summary events and routes them through the single
// `handleUserWsEvent` invalidation path (wsInvalidation.ts), which patches or
// invalidates the smallest relevant RTK Query cache entries. There is no second
// connection and no durable full-data stream.
//
// Auth model: browsers open `/api/v1/user-ws` with the Hub session cookie (the
// Hub checks Origin == ui_origin on cookie WebSocket upgrades and re-validates the
// session while the socket lives). Every other browser stream (tool activity,
// live voice, agent and shell panes, shared-browser viewer, LSP) uses the same
// cookie + expected_user path (userStreamUrl.ts). The Hub's `?ticket=` path is
// left for non-browser clients; no UI code mints one.
// The packaged Electron app loads the Hub HTTPS origin and takes
// this same cookie path (Chromium carries the HttpOnly OIDC session cookie); its
// preload exposes no bearer-token bridge. See ElectronDeviceAuthGate.

// Hub keeps user WebSockets open by waiting for occasional client frames. Send a
// lightweight heartbeat well below the server idle timeout so healthy browser
// sockets do not reconnect/resync every minute.
const HEARTBEAT_INTERVAL_MS = 25000;
// The 'initial' resync waits at most this long for GETs that were still in flight when
// the socket became ready, then refetches each one once it settles.
const INITIAL_PENDING_WAIT_MS = 10000;
const INITIAL_PENDING_POLL_MS = 250;

// Focus context read at WS-event time. Only focusedChainId is consumed (targets
// an extra chain-view refresh for the chain the user is viewing); the shell
// populates it from the live route. Foreground notification suppression derives
// the open conversation from the route hash directly (see notificationService).
export type UserWsContext = {
  focusedChainId?: string;
};

// UserWsConnectionEnv is what the connection loop needs from the outside world. The
// defaults are the real ones; tests replace the socket, URL, auth probe and handlers.
export type UserWsConnectionEnv = {
  dispatch: any;
  getCtx?: () => UserWsContext;
  tracker?: UserWsStreamTracker;
  createSocket?: (url: string) => WebSocket;
  resolveUrl?: () => Promise<string>;
  probeAuth?: () => Promise<AuthProbeResult>;
  isElectron?: () => boolean;
  handleEvent?: (dispatch: any, payload: any, ctx: UserWsContext) => void;
  fullResync?: (dispatch: any) => void;
  // Q2b: the tab's frame consumer. The leader layer passes one that outlives a single
  // connection loop (it keeps the tracker and catalog cursor across a leader change);
  // without it the loop creates and owns its own.
  consumer?: UserWsFrameConsumer;
  // Q2b: called with every parsed frame before it is handled; the leader relays it.
  onFrame?: (payload: any) => void;
};

// UserWsFrameConsumer turns user-socket frames into store updates for ONE tab: stream
// tracking (gap / epoch / resync_required), the resync scheduler, catalog replay and
// the cursor, and handleUserWsEvent. It does not own a socket: the connection loop feeds
// it frames from its own socket, and a follower tab feeds it frames relayed by the
// leader tab (Q2b), so both run the same code.
export type UserWsFrameConsumer = {
  readonly catalogCursor: string | undefined;
  // send is the socket's send for a leader or a single tab, null for a follower (only the
  // socket owner asks the hub for the next catalog page).
  receive(payload: any, send: ((message: string) => void) | null): void;
  cancelPaging(): void;
  cancelResync(): void;
  stop(): void;
};

const CATALOG_CURSOR_RE = /^[0-9]{1,20}$/;

export function createUserWsFrameConsumer(env: Pick<UserWsConnectionEnv, 'dispatch' | 'getCtx' | 'tracker' | 'handleEvent' | 'fullResync'>): UserWsFrameConsumer {
  const dispatch = env.dispatch;
  const getCtx = env.getCtx ?? (() => ({}));
  const tracker = env.tracker ?? new UserWsStreamTracker();
  const handleEvent = env.handleEvent ?? handleUserWsEvent;
  const fullResync = env.fullResync ?? resyncAfterReconnect;
  let catalogCursor: string | undefined;
  let stopped = false;
  let catalogPageTimer: number | undefined;
  let pendingWaitTimer: number | undefined;
  let lastReadyAt = 0;

  // First open: only a query whose request STARTED before the socket was subscribed can
  // have missed an event, so refetch just those (fulfilled now, in-flight once they
  // settle) rather than invalidating every tag.
  const resyncQueriesStartedBefore = (readyAt: number) => {
    dispatch((innerDispatch: any, getState: any) => {
      const queries = () => getState()?.[heimdallApi.reducerPath]?.queries || {};
      const refetched = new Set<string>();
      const deadline = Date.now() + INITIAL_PENDING_WAIT_MS;
      const sweep = () => {
        pendingWaitTimer = undefined;
        if (stopped) return;
        let waiting = false;
        for (const [key, entry] of Object.entries<any>(queries())) {
          if (refetched.has(key)) continue;
          if (staleQueriesBefore({ [key]: entry }, readyAt).length === 0) continue;
          if (entry.status === 'pending') { waiting = true; continue; }
          refetched.add(key);
          const endpoint = (heimdallApi.endpoints as any)[entry.endpointName];
          if (!endpoint?.initiate) continue;
          try {
            innerDispatch(endpoint.initiate(entry.originalArgs, { subscribe: false, forceRefetch: true }));
          } catch { /* a refetch must never break the socket */ }
        }
        if (waiting && Date.now() < deadline) pendingWaitTimer = window.setTimeout(sweep, INITIAL_PENDING_POLL_MS);
      };
      sweep();
    });
  };

  const runResync = (reason: UserWsResyncReason, readyAt: number) => {
    // Ready already starts the live handshake synchronously, before any frames.
    if (reason === 'initial') {
      resyncQueriesStartedBefore(readyAt);
    } else {
      fullResync(dispatch);
    }
    try {
      window.dispatchEvent(new CustomEvent(USER_WS_RESYNC_EVENT, { detail: { reason } }));
    } catch { /* ignore */ }
    if (reason === 'reconnect') window.dispatchEvent(new CustomEvent('heimdall:user-ws-reconnected'));
  };
  const scheduler = createResyncScheduler((reason) => runResync(reason, lastReadyAt));

  const cancelPaging = () => {
    if (catalogPageTimer) window.clearTimeout(catalogPageTimer);
    catalogPageTimer = undefined;
  };

  const adoptCursor = (cursor: unknown) => {
    if (typeof cursor === 'string' && CATALOG_CURSOR_RE.test(cursor)) catalogCursor = cursor;
  };

  return {
    get catalogCursor() { return catalogCursor; },
    receive(payload: any, send: ((message: string) => void) | null) {
      if (stopped) return;
      if (payload?.type === 'user_ws_ready') {
        lastReadyAt = Date.now();
        scheduler.trigger(tracker.onReady(payload));
        return;
      }
      const verdict = tracker.onEvent(payload);
      if (verdict.resync) scheduler.trigger(verdict.resync);
      if (verdict.deliver && payload?.type === 'catalog_watermark') {
        adoptCursor(payload.catalog_cursor);
      } else if (verdict.deliver && payload?.type === 'catalog_replay') {
        if (payload.cursor_expired) scheduler.trigger('reconnect');
        for (const envelope of Array.isArray(payload.events) ? payload.events : []) {
          const entity: EventEnvelope['entity'] | undefined = envelope.entity;
          if (!entity || !entity.id || (entity.kind !== 'task' && entity.kind !== 'chain')) continue;
          const task = entity.kind === 'task';
          const chainId = task ? envelope.data?.chain_id : entity.id;
          handleEvent(dispatch, {
            type: 'resource_changed', resource: task ? 'task' : 'task_chain',
            resource_id: entity.id, change: 'updated',
            summary: { chain_id: chainId, task_id: task ? entity.id : undefined },
          }, getCtx());
        }
        adoptCursor(payload.catalog_cursor);
        if (payload.has_more && send && !catalogPageTimer) {
          catalogPageTimer = window.setTimeout(() => {
            catalogPageTimer = undefined;
            send(JSON.stringify({ type: 'catalog_next' }));
          }, 300);
        }
      } else if (verdict.deliver) handleEvent(dispatch, payload, getCtx());
    },
    cancelPaging,
    cancelResync: () => scheduler.cancel(),
    stop() {
      stopped = true;
      scheduler.cancel();
      cancelPaging();
      if (pendingWaitTimer) window.clearTimeout(pendingWaitTimer);
      pendingWaitTimer = undefined;
    },
  };
}

// The handle startUserWsConnection returns: call it to stop the loop. resume(force)
// restarts a parked loop; force skips the "this tab is visible" check and is used when
// another tab of this browser was focused (the leader may be a background tab).
export type UserWsConnectionHandle = (() => void) & { resume: (force?: boolean) => void };

// startUserWsConnection runs one user WebSocket until the returned stop function is
// called. Lifecycle:
//   connect -> user_ws_ready (subscribed: resync 'initial' first time, 'reconnect' after)
//   -> events (gap / resync_required -> coalesced resync) -> close
//   close 4401/4403, or a pre-ready close whose /api/v1/me probe says 401/403, or a
//   resolveUrl rejecting with UserWsAuthError: PARK (no more retries)
//   close 4409 (replaced by a newer socket of this user): PARK until focus (not 'online')
//   any other close: retry after a capped, jittered delay, at least the close reason's
//   retry_ms hint; after MAX_CONSECUTIVE_FAILURES connects without a stable ready (one
//   that lasted STABLE_CONNECTION_MS): PARK
//   parked: resume on 'online', window focus or the tab becoming visible.
export function startUserWsConnection(env: UserWsConnectionEnv): UserWsConnectionHandle {
  const dispatch = env.dispatch;
  const createSocket = env.createSocket ?? ((url: string) => new WebSocket(url));
  const resolveUrl = env.resolveUrl ?? (() => authenticatedStreamUrl('/api/v1/user-ws'));
  const probeAuth = env.probeAuth ?? (() => probeUserAuth(apiAbsoluteUrl('/api/v1/me')));
  const isElectron = env.isElectron ?? (() => false);
  const ownsConsumer = !env.consumer;
  const consumer = env.consumer ?? createUserWsFrameConsumer(env);
  let stopped = false;
  let socket: WebSocket | null = null;
  let reconnectTimer: number | undefined;
  let heartbeatTimer: number | undefined;
  // Consecutive connects that never reached a STABLE ready: a connect that failed, or
  // one that closed within STABLE_CONNECTION_MS of user_ws_ready. Reset only once a
  // connection has stayed ready that long (stableTimer).
  let failures = 0;
  let stableTimer: number | undefined;
  // Set when retrying stopped on its own (auth, replaced, or too many failures); cleared
  // by the online/visibility/focus listeners below. A 4409 park ignores 'online': the
  // user has to come back to the app, or two old tabs would evict each other in a loop.
  let parked = false;
  let parkedByReplace = false;

  const sendOnSocket = (message: string) => {
    if (socket?.readyState === 1 /* OPEN */) socket.send(message);
  };

  const clearStableTimer = () => {
    if (stableTimer) window.clearTimeout(stableTimer);
    stableTimer = undefined;
  };

  const clearHeartbeat = () => {
    consumer.cancelPaging();
    if (heartbeatTimer) window.clearInterval(heartbeatTimer);
    heartbeatTimer = undefined;
  };

  const startHeartbeat = () => {
    clearHeartbeat();
    heartbeatTimer = window.setInterval(() => {
      if (!socket || socket.readyState !== 1 /* OPEN */) return;
      try {
        socket.send(JSON.stringify({ type: 'client_heartbeat', at: Date.now() }));
        void refreshMcpWorkerRegistration();
      } catch (_err) {
        try { socket.close(); } catch { /* ignore */ }
      }
    }, HEARTBEAT_INTERVAL_MS);
  };

  const park = (message: string) => {
    parked = true;
    dispatch(userWsError(message));
  };

  const scheduleReconnect = (minDelayMs = 0) => {
    if (stopped || parked) return;
    if (failures >= MAX_CONSECUTIVE_FAILURES) {
      park('User WebSocket unavailable; will retry when the app is focused or back online');
      return;
    }
    const delay = Math.max(reconnectDelayMs(failures), minDelayMs);
    failures += 1;
    reconnectTimer = window.setTimeout(() => { reconnectTimer = undefined; void connect(); }, delay);
  };

  // A browser cannot see why an upgrade was refused (it is reported as 1006), so a
  // socket that closed without ever becoming ready asks /api/v1/me. 401/403 stops
  // retrying (and the shell's fetch observer shows the signed-out / denied screen);
  // anything else is an outage and is retried with backoff.
  const onCloseBeforeReady = async () => {
    if (isElectron()) { scheduleReconnect(); return; }
    const verdict = await probeAuth();
    if (stopped) return;
    if (verdict === 'unauthenticated' || verdict === 'forbidden') {
      park(verdict === 'unauthenticated' ? 'Signed out' : 'Access denied');
      return;
    }
    scheduleReconnect();
  };

  const connect = async () => {
    if (stopped || parked) return;
    dispatch(userWsConnecting());
    let ready = false;
    try {
      const url = await resolveUrl();
      if (!url || stopped) return;
      const cursor = consumer.catalogCursor;
      const catalogUrl = cursor ? url + (url.includes('?') ? '&' : '?') + 'catalog_cursor=' + encodeURIComponent(cursor) : url;
      socket = createSocket(catalogUrl);
    } catch (err: any) {
      if (err instanceof UserWsAuthError) {
        park(err.message || 'WebSocket authentication failed');
        return;
      }
      dispatch(userWsError(String(err?.message || err || 'WebSocket construction failed')));
      scheduleReconnect();
      return;
    }

    socket.onopen = () => {
      startHeartbeat();
    };

    socket.onmessage = (event) => {
      let payload: any;
      try {
        payload = JSON.parse(event.data);
      } catch {
        return;
      }
      if (env.onFrame) {
        try { env.onFrame(payload); } catch { /* relaying must never break the socket */ }
      }
      if (payload?.type === 'user_ws_ready') {
        void refreshMcpWorkerRegistration();
        // Ready, not open, is "subscribed": the hub registers the socket and then sends
        // ready, so every event after it is delivered.
        ready = true;
        if (stableTimer) window.clearTimeout(stableTimer);
        stableTimer = window.setTimeout(() => { stableTimer = undefined; failures = 0; }, STABLE_CONNECTION_MS);
        dispatch(userWsConnected());
      }
      consumer.receive(payload, sendOnSocket);
    };

    socket.onerror = () => {
      dispatch(userWsError('User WebSocket connection error'));
    };

    socket.onclose = (event) => {
      void setMcpWorkerEnabled(false).catch(() => {});
      clearHeartbeat();
      clearStableTimer();
      socket = null;
      if (stopped) return;
      const kind = classifyClose(event?.code);
      if (kind === 'auth' || kind === 'forbidden') {
        park(kind === 'auth' ? 'Signed out' : 'Access denied');
        if (kind === 'auth') window.dispatchEvent(new CustomEvent('heimdall:api-unauthenticated'));
        return;
      }
      if (kind === 'replaced') {
        parkedByReplace = true;
        park('User WebSocket replaced by a newer connection; will reconnect when the app is focused');
        return;
      }
      dispatch(userWsDisconnected());
      if (!ready && kind === 'unknown') { void onCloseBeforeReady(); return; }
      scheduleReconnect(retryHintMs(event?.reason) ?? 0);
    };
  };

  // Resume a parked socket when there is reason to think it may work now.
  const resume = (force = false, source = '') => {
    if (stopped || !parked) return;
    if (!force && typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
    if (parkedByReplace && source === 'online') return;
    parked = false;
    parkedByReplace = false;
    failures = 0;
    void connect();
  };
  const onOnline = () => resume(false, 'online');
  const onFocus = () => resume(false, 'focus');
  // REQ-SWFIX-STALE-1: the hub says this context's account is no longer the session's.
  // Drop the old account's socket now; the auth gate remounts the shell (and a new
  // connection loop) once it has resynced.
  const onAccountMismatch = () => {
    if (stopped) return;
    parked = true;
    if (reconnectTimer) window.clearTimeout(reconnectTimer);
    reconnectTimer = undefined;
    consumer.cancelResync();
    clearHeartbeat();
    clearStableTimer();
    const old = socket;
    socket = null;
    if (old) {
      old.onclose = null; old.onerror = null; old.onmessage = null; old.onopen = null;
      try { old.close(); } catch { /* ignore */ }
    }
    dispatch(userWsDisconnected());
  };
  window.addEventListener(ACCOUNT_MISMATCH_EVENT, onAccountMismatch);
  window.addEventListener('online', onOnline);
  window.addEventListener('focus', onFocus);
  document.addEventListener('visibilitychange', onFocus);

  void connect();

  const stop = () => {
    stopped = true;
    if (ownsConsumer) consumer.stop();
    window.removeEventListener(ACCOUNT_MISMATCH_EVENT, onAccountMismatch);
    window.removeEventListener('online', onOnline);
    window.removeEventListener('focus', onFocus);
    document.removeEventListener('visibilitychange', onFocus);
    if (reconnectTimer) window.clearTimeout(reconnectTimer);
    clearStableTimer();
    clearHeartbeat();
    if (socket) {
      void setMcpWorkerEnabled(false).catch(() => {});
      socket.onclose = null;
      socket.onerror = null;
      socket.onmessage = null;
      socket.onopen = null;
      try { socket.close(); } catch { /* ignore */ }
      socket = null;
    }
  };
  return Object.assign(stop, { resume: (force = false) => resume(force, force ? 'peer' : 'focus') });
}

// ---------------------------------------------------------------------------
// Q2b (Q0 design section 5): one user event socket per browser, not per tab.
//
// Tabs of one user elect a leader with the Web Lock `heimdall:user-ws:<user id>`; only
// the leader opens /api/v1/user-ws. It posts every frame, and its connection status, on
// the BroadcastChannel of the same name; followers feed the frames to their own
// UserWsFrameConsumer, so every tab runs the same tracker, resync and handleUserWsEvent
// path as a socket of its own would.
//
// - Join: a follower posts `hello`; the leader answers `state` (status, ready stream
//   position, catalog cursor) and the follower runs its 'initial' resync from that point.
//   Frames that arrive before it is in sync are dropped; the resync covers them.
// - Leader change: the browser releases the lock when the leader tab closes or crashes.
//   The next tab connects with the last catalog cursor it saw; its ready is relayed and
//   every tab runs the 'reconnect' resync, as after any reconnect.
// - Frozen leader: the leader posts `tick` every HEARTBEAT_INTERVAL_MS. A VISIBLE follower
//   that has heard nothing from the leader for LEADER_SILENCE_MS steals the lock. The old
//   leader's lock request then rejects and it steps down when it thaws; followers only
//   accept messages from the tab that announced itself as leader last.
// - Focus: a follower that is focused asks the leader to resume a parked socket (4409,
//   sign-out, too many failures), since the leader may be a background tab.
// - Fallback: without Web Locks, BroadcastChannel or a user id, the tab opens its own
//   socket as before (the hub's ws.user cap still applies).
// ---------------------------------------------------------------------------

export const LEADER_SILENCE_MS = 70000;
export const LEADER_WATCH_INTERVAL_MS = 5000;

// The parts of the Web Locks API this uses (navigator.locks).
export type UserWsLockManager = {
  request(name: string, options: { signal?: AbortSignal; steal?: boolean }, callback: (lock: unknown) => Promise<void> | void): Promise<unknown>;
};
// The parts of BroadcastChannel this uses.
export type UserWsChannel = {
  postMessage(message: any): void;
  onmessage: ((event: { data: any }) => void) | null;
  close(): void;
};

export type UserWsBrowserEnv = UserWsConnectionEnv & {
  userId?: string;
  // null forces the per-tab fallback; undefined uses the browser's own.
  locks?: UserWsLockManager | null;
  createChannel?: ((name: string) => UserWsChannel) | null;
  tabId?: string;
  // Observability for tests: 'leader' | 'follower' | 'fallback'.
  onRole?: (role: UserWsTabRole) => void;
};

export type UserWsTabRole = 'leader' | 'follower' | 'fallback';

type RelayMessage = { v: 1; from: string; kind: string; [key: string]: any };

const STATUS_ACTION_TYPES = new Set<string>([userWsConnecting.type, userWsConnected.type, userWsDisconnected.type, userWsError.type]);

function defaultLocks(): UserWsLockManager | null {
  try {
    const locks = (globalThis as any).navigator?.locks;
    return locks && typeof locks.request === 'function' ? locks : null;
  } catch { return null; }
}

function defaultChannelFactory(): ((name: string) => UserWsChannel) | null {
  const BC = (globalThis as any).BroadcastChannel;
  return typeof BC === 'function' ? (name: string) => new BC(name) : null;
}

function randomTabId(): string {
  try { return (globalThis as any).crypto.randomUUID(); } catch { return `tab-${Date.now()}-${Math.random().toString(36).slice(2)}`; }
}

// startUserWsBrowserConnection is what the shell runs: leader election when the browser
// supports it, the plain per-tab loop otherwise.
export function startUserWsBrowserConnection(env: UserWsBrowserEnv): () => void {
  const locks = env.locks === undefined ? defaultLocks() : env.locks;
  const createChannel = env.createChannel === undefined ? defaultChannelFactory() : env.createChannel;
  const userId = String(env.userId || '').trim();
  if (!locks || !createChannel || !userId) {
    env.onRole?.('fallback');
    return startUserWsConnection(env);
  }
  let channel: UserWsChannel;
  try { channel = createChannel(`heimdall:user-ws:${userId}`); } catch {
    env.onRole?.('fallback');
    return startUserWsConnection(env);
  }

  const dispatch = env.dispatch;
  const name = `heimdall:user-ws:${userId}`;
  const tabId = env.tabId || randomTabId();
  const consumer = createUserWsFrameConsumer(env);
  let stopped = false;
  let role: 'leader' | 'follower' = 'follower';

  // Leader state.
  let conn: UserWsConnectionHandle | null = null;
  let releaseLock: (() => void) | null = null;
  let tickTimer: number | undefined;
  let lastStatus: any = null;
  let leaderReady = false;
  let readyEpoch: string | null = null;
  let lastSeq = 0;

  // Follower state.
  let leaderId: string | null = null;
  let lastLeaderAt = Date.now();
  let synced = false;

  const post = (kind: string, extra: Record<string, unknown> = {}) => {
    if (stopped) return;
    try { channel.postMessage({ v: 1, from: tabId, kind, ...extra }); } catch { /* channel closed */ }
  };

  const setRole = (next: 'leader' | 'follower') => {
    role = next;
    env.onRole?.(next);
  };

  // The leader's own status actions also go to the followers, so every tab shows the
  // same connection state.
  const leaderDispatch = (action: any) => {
    if (action && typeof action === 'object' && STATUS_ACTION_TYPES.has(action.type)) {
      lastStatus = action;
      if (action.type !== userWsConnected.type) leaderReady = false;
      post('status', { action });
    }
    return dispatch(action);
  };

  const relayFrame = (payload: any) => {
    if (payload?.type === 'user_ws_ready') {
      leaderReady = true;
      readyEpoch = typeof payload.stream_epoch === 'string' ? payload.stream_epoch : null;
      lastSeq = Number.isFinite(payload.stream_seq) ? Number(payload.stream_seq) : 0;
    } else if (typeof payload?.stream_seq === 'number' && payload.stream_epoch === readyEpoch && payload.stream_seq > lastSeq) {
      lastSeq = payload.stream_seq;
    }
    post('frame', { payload });
  };

  const lead = (release: () => void) => {
    releaseLock = release;
    leaderId = tabId;
    lastStatus = null;
    leaderReady = false;
    setRole('leader');
    post('leader');
    tickTimer = window.setInterval(() => post('tick'), HEARTBEAT_INTERVAL_MS);
    conn = startUserWsConnection({ ...env, dispatch: leaderDispatch, consumer, onFrame: relayFrame });
  };

  const stepDown = () => {
    if (tickTimer) window.clearInterval(tickTimer);
    tickTimer = undefined;
    const c = conn;
    conn = null;
    c?.();
    const release = releaseLock;
    releaseLock = null;
    release?.();
    leaderId = null;
    lastLeaderAt = Date.now();
    setRole('follower');
  };

  // Each request has a generation; a rejected or granted request that is no longer the
  // current one is ignored (we aborted it to steal, or we are stopping).
  let lockGen = 0;
  let queued: AbortController | null = null;
  const acquire = (steal: boolean) => {
    const gen = ++lockGen;
    const previous = queued;
    queued = null;
    previous?.abort();
    const ctl = steal ? null : new AbortController();
    queued = ctl;
    let p: Promise<unknown>;
    try {
      p = locks.request(name, steal ? { steal: true } : { signal: ctl!.signal }, () => {
        if (stopped || gen !== lockGen) return undefined;
        queued = null;
        return new Promise<void>((resolve) => lead(resolve));
      });
    } catch {
      return;
    }
    Promise.resolve(p).catch(() => {
      // Rejected: aborted by us (stale generation), or the lock was stolen from this tab.
      if (stopped || gen !== lockGen) return;
      if (role === 'leader') stepDown();
      acquire(false);
    });
  };

  const followerReceive = (m: RelayMessage) => {
    if (m.kind === 'leader') {
      leaderId = m.from;
      lastLeaderAt = Date.now();
      return;
    }
    if (m.kind === 'state' && m.to !== tabId) return;
    if (leaderId === null) leaderId = m.from;
    if (m.from !== leaderId) return; // a stale (stolen-from) leader still relaying
    lastLeaderAt = Date.now();
    switch (m.kind) {
      case 'state': {
        if (m.status) dispatch(m.status);
        if (m.ready && !synced) {
          synced = true;
          void refreshMcpWorkerRegistration();
          consumer.receive({ type: 'user_ws_ready', stream_epoch: m.ready.stream_epoch, stream_seq: m.ready.stream_seq, relayed: true }, null);
        }
        return;
      }
      case 'frame': {
        const payload = m.payload;
        if (payload?.type === 'user_ws_ready') {
          synced = true;
          void refreshMcpWorkerRegistration();
          consumer.receive(payload, null);
        } else if (synced) {
          consumer.receive(payload, null);
        }
        return;
      }
      case 'status': {
        const action = m.action;
        if (!action || !STATUS_ACTION_TYPES.has(action.type)) return;
        // The leader's socket closed: as the socket owner does, stop the MCP worker
        // until the next ready.
        if (action.type === userWsDisconnected.type || action.type === userWsError.type) void setMcpWorkerEnabled(false).catch(() => {});
        dispatch(action);
        return;
      }
      case 'tick':
        void refreshMcpWorkerRegistration();
        return;
      default:
    }
  };

  channel.onmessage = (event) => {
    const m = event?.data as RelayMessage;
    if (stopped || !m || m.v !== 1 || typeof m.from !== 'string' || m.from === tabId) return;
    if (role === 'leader') {
      if (m.kind === 'hello') {
        post('state', {
          to: m.from,
          status: lastStatus,
          ready: leaderReady ? { stream_epoch: readyEpoch, stream_seq: lastSeq } : null,
        });
      } else if (m.kind === 'resume') {
        conn?.resume(true);
      } else if (m.kind === 'leader') {
        // Another tab took the lock (it stole it while this one was frozen). The lock
        // request's rejection steps this tab down; nothing to do here.
      }
      return;
    }
    if (m.kind === 'hello' || m.kind === 'resume') return;
    followerReceive(m);
  };

  const visible = () => typeof document === 'undefined' || document.visibilityState !== 'hidden';

  // Frozen-leader watch: only a visible follower takes over.
  const watchTimer = window.setInterval(() => {
    if (stopped || role !== 'follower' || !visible()) return;
    if (Date.now() - lastLeaderAt < LEADER_SILENCE_MS) return;
    lastLeaderAt = Date.now();
    acquire(true);
  }, LEADER_WATCH_INTERVAL_MS);

  const onFocus = () => {
    if (role === 'follower' && visible()) post('resume');
  };
  window.addEventListener('focus', onFocus);
  document.addEventListener('visibilitychange', onFocus);

  setRole('follower');
  acquire(false);
  post('hello');

  return () => {
    if (stopped) return;
    window.clearInterval(watchTimer);
    window.removeEventListener('focus', onFocus);
    document.removeEventListener('visibilitychange', onFocus);
    if (role === 'leader') stepDown();
    stopped = true;
    lockGen += 1;
    queued?.abort();
    queued = null;
    consumer.stop();
    channel.onmessage = null;
    try { channel.close(); } catch { /* ignore */ }
  };
}

// React hook form: pass a ref-like object whose `.current` is the live ctx, and the
// signed-in user's id (it names the per-user Web Lock and BroadcastChannel; without it
// the tab opens its own socket).
export function useUserWebSocket(ctxRef?: { current: UserWsContext }, userId?: string): { status: string; connected: boolean } {
  const dispatch = useDispatch<any>();
  // Connect once for the shell's lifetime (and again if the user changes). ctxRef is read
  // at event time, so it does not need to be a dependency. The stream tracker is created
  // per connection loop (the frame consumer's default), not held in a ref: a ref survives
  // React StrictMode's dev unmount/remount, which made the remounted loop's first ready
  // look like a 'reconnect' (full invalidation) instead of 'initial'.
  // eslint-disable-next-line react-hooks/exhaustive-deps
  useEffect(() => startUserWsBrowserConnection({ dispatch, getCtx: () => ctxRef?.current || {}, userId }), [dispatch, userId]);

  const status = useSelector((state: any) => state?.chat?.session?.wsStatus || 'idle');
  const connected = useSelector((state: any) => Boolean(state?.chat?.session?.wsConnected));
  return { status, connected };
}
