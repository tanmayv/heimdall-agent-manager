// The per-user Durable Object's control logic (C2.1; plan docs/plans/c2-cloudflare-
// worker-increments.md §2.1–§2.2).
//
// Two independent tokens per container start, both 32 random bytes:
// - the STATE token (HEIMDALL_STATE_TOKEN) gates the container's state routes. It
//   never leaves the DO except into the container env; storage keeps only its SHA-256.
// - the BOOT token (HEIMDALL_BOOT_TOKEN) is for C3's report to the hub. The hub gets
//   only boot_verifier = SHA-256(boot token). The DO never keeps the boot token; it
//   keeps the verifier for the life of the start and returns it on every start and in
//   status, so a lost first response or an enrol-started container still yields it.
// Start is idempotent: a start while a container runs keeps its tokens (the library
// ignores a second start, so rotating would lock the running bridge out).
// Stop only signals SIGTERM. The state token stays valid while the bridge drains and
// saves (C0 change 3), until the exit is observed or the drain deadline passes; at
// the deadline a container that has not exited is hard-stopped, then the tokens go.
// A container that runs while our phase says 'stopped' (hung drain, failed start,
// lost storage) is always hard-stopped before anything else happens.
// Destroy hard-stops and deletes OUR keys only, never storage.deleteAll() (C0 change 5).
// Activity expiry renews while the hub is active; after HUB_SILENCE_LIMIT of hub
// silence it stops the container (a backstop; C5 owns the idle policy). Only start
// and status count as hub activity; the hub reads status every 5 min while it wants
// a bridge up (its keepalive), and the next check is set for when the limit would pass.
// Every env name has the HEIMDALL_ prefix, which ham-bridge strips from agent
// environments (C0 change 7). Nothing from a request reaches the container.

import { constantTimeEqual, sha256Hex, toHex } from './auth.ts';
import { deriveOwnerKeys } from './crypto.ts';
import { StateStore, type StateResult } from './state.ts';
import type { Bytes, ContainerControl, Random, Storage, WorkerConfig } from './types.ts';

export type Phase = 'stopped' | 'running' | 'draining';

/** Storage keys of the control plane; destroy deletes exactly these. */
export const CONTROL_KEYS = ['phase', 'state_token_sha256', 'boot_verifier', 'start_id', 'started_at', 'drain_deadline', 'hub_seen_at'] as const;

/** Where the owner id is kept so lifecycle hooks work after a DO restart. Not a secret. */
export const OWNER_KEY = 'owner';

/** The longest wait between activity checks (the Container's sleepAfter, 30 min). */
export const ACTIVITY_CHECK_MAX_MS = 30 * 60 * 1000;

/**
 * The Container's sleepAfter before any check has re-timed it: after a start (the
 * library renews with it in start()) and after a DO restart (it lives in memory). At
 * most the silence limit, so a hub that goes silent right away is caught at the limit.
 */
export function baseSleepAfter(hubSilenceLimitMs: number): string {
  return `${Math.ceil(Math.max(1000, Math.min(ACTIVITY_CHECK_MAX_MS, hubSilenceLimitMs)) / 1000)}s`;
}

/**
 * The owner of this DO for lifecycle hooks (exit, error, activity expiry), which run
 * without a hub request: the DO name when the runtime provides it, else the owner
 * recorded by the first control call.
 */
export async function resolveOwner(idName: string | undefined | null, storage: Storage): Promise<string | null> {
  if (idName) return idName;
  return (await storage.get<string>(OWNER_KEY)) ?? null;
}

/** Result of a control operation: an HTTP status and a JSON body with no secret. */
export interface OpResult {
  status: number;
  body: Record<string, unknown>;
}

export class RemoteBridgeCore {
  readonly owner: string;
  readonly storage: Storage;
  readonly container: ContainerControl;
  readonly config: WorkerConfig;
  readonly random: Random;
  readonly now: () => number;
  private queue: Promise<unknown> = Promise.resolve();
  private store: StateStore | null = null;

  constructor(owner: string, storage: Storage, container: ContainerControl, config: WorkerConfig, random: Random, now: () => number = Date.now) {
    this.owner = owner;
    this.storage = storage;
    this.container = container;
    this.config = config;
    this.random = random;
    this.now = now;
  }

  /** The state store, built on first use from STATE_KEY (null when it is not set). */
  private async state(): Promise<StateStore | null> {
    if (this.store) return this.store;
    if (!this.config.stateKey) return null;
    this.store = new StateStore(this.owner, this.storage, await deriveOwnerKeys(this.config.stateKey as Bytes, this.owner), this.random);
    return this.store;
  }

  /** Run operations one at a time (a DO may interleave requests across awaits). */
  private serial<T>(fn: () => Promise<T>): Promise<T> {
    const next = this.queue.then(fn, fn);
    this.queue = next.catch(() => undefined);
    return next;
  }

  /** The container environment. Fixed names and sources; all HEIMDALL_*. */
  containerEnv(stateToken: string, bootToken: string, startId: string, stateSecret: string): Record<string, string> {
    return {
      HEIMDALL_REMOTE_OWNER: this.owner,
      HEIMDALL_HUB_URL: this.config.hubUrl,
      HEIMDALL_STATE_URL: `${this.config.workerOrigin}/v1/c/${this.owner}/state`,
      HEIMDALL_STATE_TOKEN: stateToken,
      HEIMDALL_BOOT_TOKEN: bootToken,
      HEIMDALL_START_ID: startId,
      HEIMDALL_STATE_SECRET: stateSecret,
    };
  }

  private async clearStart(): Promise<void> {
    for (const k of ['state_token_sha256', 'boot_verifier', 'start_id', 'started_at', 'drain_deadline'] as const) await this.storage.delete(k);
    await this.storage.put('phase', 'stopped');
  }

  /** Hard-stop a container that is still running although its start is over. */
  private async killIfRunning(): Promise<void> {
    if (await this.container.running()) await this.container.destroy();
  }

  /**
   * The phase after settling: a passed drain deadline hard-stops the container, then
   * clears the tokens; a container that is gone loses its tokens; a container running
   * while we say 'stopped' is hard-stopped. Afterwards 'stopped' means no container.
   */
  private async phase(): Promise<Phase> {
    const p = ((await this.storage.get<Phase>('phase')) ?? 'stopped') as Phase;
    if (p === 'draining') {
      const deadline = (await this.storage.get<number>('drain_deadline')) ?? 0;
      if (!(await this.container.running())) {
        await this.clearStart();
        return 'stopped';
      }
      if (this.now() >= deadline) {
        // Kill first, then clear: ops are serialized, so a save either landed before
        // this point or is refused afterwards; it is never half-accepted.
        await this.container.destroy();
        await this.clearStart();
        return 'stopped';
      }
      return 'draining';
    }
    if (p === 'running') {
      if (!(await this.container.running())) {
        // It exited without the exit hook reaching us: its token dies with it.
        await this.clearStart();
        return 'stopped';
      }
      return 'running';
    }
    await this.killIfRunning();
    return 'stopped';
  }

  private async touchHub(): Promise<void> {
    await this.storage.put('hub_seen_at', this.now());
  }

  start(): Promise<OpResult> {
    return this.serial(async () => {
      await this.touchHub();
      const p = await this.phase();
      // Still draining: a start now would be ignored by the library, so the hub
      // retries (C1.2 retries 5xx). After the deadline phase() has hard-stopped it.
      if (p === 'draining') return { status: 503, body: { error: 'draining' } };
      if (p === 'running') {
        return {
          status: 200,
          body: {
            state: 'running',
            start_id: (await this.storage.get<string>('start_id')) ?? null,
            boot_verifier: (await this.storage.get<string>('boot_verifier')) ?? null,
          },
        };
      }
      return this.freshStartLocked({});
    });
  }

  /**
   * Start a new container (the phase is 'stopped'). extraEnv carries only the
   * enrolment's HEIMDALL_PAIR_* values, passed to this one start and never stored.
   */
  private async freshStartLocked(extraEnv: Record<string, string>): Promise<OpResult> {
    {
      const stateToken = toHex(this.random.bytes(32));
      const bootToken = toHex(this.random.bytes(32));
      const startId = toHex(this.random.bytes(16));
      const verifier = await sha256Hex(bootToken);
      await this.storage.put('state_token_sha256', await sha256Hex(stateToken));
      await this.storage.put('boot_verifier', verifier);
      await this.storage.put('start_id', startId);
      await this.storage.put('started_at', this.now());
      await this.storage.put('phase', 'running');
      try {
        const store = await this.state();
        if (!store) throw new Error('STATE_KEY is not configured');
        await this.container.start({ ...this.containerEnv(stateToken, bootToken, startId, toHex(await store.secret())), ...extraEnv });
      } catch (e) {
        // It may have come up before failing: never leave it running untracked.
        try {
          await this.killIfRunning();
        } finally {
          await this.clearStart();
        }
        throw e;
      }
      return { status: 200, body: { state: 'running', start_id: startId, boot_verifier: verifier } };
    }
  }

  /**
   * Enrolment (C2.3): the ticket was verified by the Worker. Single-use nonce, refuse
   * while a container is active, reset the state for this enrolment in one
   * transaction, then start with the pair env. code and pairSalt are never stored.
   */
  enrol(nonce: string, expS: number, code: string, pairSalt: string): Promise<OpResult> {
    return this.serial(async () => {
      const now = this.now();
      // The DO checks exp itself: a call verified just before exp may run after it,
      // and the prune below would otherwise delete this very ticket's used nonce.
      if (expS * 1000 <= now) return { status: 401, body: { error: 'invalid_ticket' } };
      for (const k of await this.storage.list('nonce/')) {
        if (((await this.storage.get<number>(k)) ?? 0) * 1000 <= now) await this.storage.delete(k);
      }
      if ((await this.storage.get(`nonce/${nonce}`)) !== undefined) return { status: 409, body: { error: 'ticket_used' } };
      const p = await this.phase();
      if (p !== 'stopped' || (await this.container.running())) return { status: 409, body: { error: 'container_active' } };
      const store = await this.state();
      if (!store) return { status: 500, body: { error: 'internal' } };
      await this.storage.transaction(async (txn) => {
        const hi = (await txn.get<number>('hi')) ?? 0;
        await txn.put(`nonce/${nonce}`, expS);
        for (const k of await txn.list('g/')) await txn.delete(k);
        for (const k of ['cur', 'prev', 'good', 'state_lost', 'secret']) await txn.delete(k);
        await txn.put('enrolled', true);
        await txn.put('hi_at_enrol', hi);
        await txn.put('last_restore', 'none');
        // The hub has not called yet: without this the silence backstop would stop
        // the enrol-started container at its first activity expiry.
        await txn.put('hub_seen_at', now);
      });
      try {
        await this.freshStartLocked({ HEIMDALL_PAIR_CODE: code, HEIMDALL_PAIR_SALT: pairSalt });
      } catch {
        // Fail closed: S is gone with this request; the browser needs a new ticket and S.
        return { status: 502, body: { error: 'start_failed' } };
      }
      return { status: 200, body: { accepted: true } };
    });
  }

  stop(): Promise<OpResult> {
    return this.serial(async () => {
      await this.touchHub();
      return this.stopLocked();
    });
  }

  private async stopLocked(): Promise<OpResult> {
    const p = await this.phase();
    if (p === 'running') {
      await this.storage.put('phase', 'draining');
      await this.storage.put('drain_deadline', this.now() + this.config.drainDeadlineMs);
      // Enforce the deadline even if nobody calls (e.g. after the silence backstop).
      await this.container.scheduleCheck(this.config.drainDeadlineMs + 1000);
      await this.container.signalStop();
      return { status: 200, body: { state: 'draining' } };
    }
    return { status: 200, body: { state: p } };
  }

  destroy(): Promise<OpResult> {
    return this.serial(async () => {
      try {
        await this.container.destroy();
      } finally {
        for (const k of CONTROL_KEYS) await this.storage.delete(k);
        // Used nonces are KEPT until their exp (enrol prunes them): deleting them here
        // would make a used, unexpired ticket valid again.
        await (await this.state())?.destroy();
      }
      return { status: 200, body: { state: 'stopped' } };
    });
  }

  status(): Promise<OpResult> {
    return this.serial(async () => {
      await this.touchHub();
      const p = await this.phase();
      await (await this.state())?.checkLost();
      return {
        status: 200,
        body: {
          state: p,
          start_id: p === 'stopped' ? null : ((await this.storage.get<string>('start_id')) ?? null),
          boot_verifier: p === 'stopped' ? null : ((await this.storage.get<string>('boot_verifier')) ?? null),
          // Filled by C2.2 (state store) and C2.3 (enrolment).
          enrolled: (await this.storage.get<boolean>('enrolled')) ?? false,
          state_lost: (await this.storage.get<boolean>('state_lost')) ?? false,
          last_restore: (await this.storage.get<string>('last_restore')) ?? 'none',
          generation: (await this.storage.get<number>('hi')) ?? 0,
        },
      };
    });
  }

  /**
   * Lifecycle hooks (exit, error). @cloudflare/containers 0.3.7 calls them from INSIDE
   * start() (onError when the container dies during start-up) and stop() (onStop via
   * syncPendingStoppedEvents), i.e. while one of our operations holds the queue. So a
   * hook never waits on the queue: it enqueues a settle and returns at once. The
   * settle clears the tokens only if no container is running, so a late event can
   * never wipe a live start.
   */
  onContainerExit(): void {
    this.settleSoon();
  }

  onContainerError(): void {
    this.settleSoon();
  }

  private settleSoon(): void {
    this.serial(async () => {
      if (!(await this.container.running())) await this.clearStart();
    }).catch(() => undefined);
  }

  /** Settle the phase now (drain-deadline alarm; tests). Never call from a hook. */
  settle(): Promise<Phase> {
    return this.serial(() => this.phase());
  }

  /** The state-token check for the container's state routes. */
  stateTokenOk(presented: string | null): Promise<boolean> {
    return this.serial(() => this.tokenOkLocked(presented));
  }

  private async tokenOkLocked(presented: string | null): Promise<boolean> {
    if (presented === null) return false;
    const p = await this.phase();
    if (p === 'stopped') return false;
    const live = await this.storage.get<string>('state_token_sha256');
    return typeof live === 'string' && constantTimeEqual(await sha256Hex(presented), live);
  }

  /** GET /v1/c/<owner>/state, with the state token. */
  stateGet(token: string | null): Promise<StateResult> {
    return this.serial(async () => {
      if (!(await this.tokenOkLocked(token))) return { status: 401, body: { error: 'unauthorized' } };
      const store = await this.state();
      if (!store) return { status: 500, body: { error: 'internal' } };
      return store.get();
    });
  }

  /** PUT /v1/c/<owner>/state/<gen>, with the state token (valid while draining too). */
  statePut(token: string | null, gen: number, body: Bytes): Promise<StateResult> {
    return this.serial(async () => {
      if (!(await this.tokenOkLocked(token))) return { status: 401, body: { error: 'unauthorized' } };
      const store = await this.state();
      if (!store) return { status: 500, body: { error: 'internal' } };
      return store.put(gen, body);
    });
  }

  /** Activity expiry: renew while the hub is active; stop after HUB_SILENCE_LIMIT. */
  onActivityExpired(): Promise<'renew' | 'stop'> {
    return this.serial(async () => {
      const seen = (await this.storage.get<number>('hub_seen_at')) ?? 0;
      if (this.now() - seen <= this.config.hubSilenceLimitMs) return 'renew';
      await this.stopLocked();
      return 'stop';
    });
  }

  /**
   * When the next activity check is due (ms from now): the moment the hub's silence
   * would pass the limit, at most ACTIVITY_CHECK_MAX_MS and at least 1 s away. So a
   * silent hub's container stops at the limit, not up to one check interval after it,
   * and a hub that keeps calling (keepalive, C5.2) moves the check on each time.
   */
  nextActivityCheckMs(): Promise<number> {
    return this.serial(async () => {
      const seen = (await this.storage.get<number>('hub_seen_at')) ?? 0;
      const left = seen + this.config.hubSilenceLimitMs - this.now() + 1;
      return Math.min(ACTIVITY_CHECK_MAX_MS, Math.max(1000, left));
    });
  }
}
