// Cloudflare adapter (C2.1): the per-user Durable Object + Container and the Worker
// entry. All decisions live in ./core (tested with node --test); this file only maps
// Cloudflare's APIs onto the core's interfaces. Pinned to @cloudflare/containers 0.3.7
// (the version the C0 spike measured). Type-checked by the C2.4 build (tsc and
// wrangler deploy --dry-run).
//
// Logging: never log request bodies, headers, keys or tokens.

import { Container } from '@cloudflare/containers';
import { baseSleepAfter, OWNER_KEY, RemoteBridgeCore, resolveOwner, type OpResult } from './core/bridge.ts';
import { parseStateKey } from './core/crypto.ts';
import { handleRequest, type ControlOp, type StateOp } from './core/router.ts';
import { parseOrigins } from './core/enrol.ts';
import { toResponse } from './core/respond.ts';
import { importTicketKey, type Ticket } from './core/ticket.ts';
import type { StateResult } from './core/state.ts';
import {
  cryptoRandom,
  DEFAULT_DRAIN_DEADLINE_MS,
  DEFAULT_HUB_SILENCE_LIMIT_MS,
  type ContainerControl,
  type Storage,
  type WorkerConfig,
  type Bytes,
} from './core/types.ts';

export interface Env {
  REMOTE_BRIDGE: DurableObjectNamespace<RemoteBridge>;
  HUB_KEY: string;            // secret: the hub's bearer key for control routes
  STATE_KEY: string;          // secret: 64 hex chars; per-owner state keys derive from it
  HUB_TICKET_PUBLIC_KEY: string; // var: b64url raw P-256 point; verifies enrol tickets
  UI_ORIGINS: string;         // var: comma-separated UI origins allowed to enrol (CORS)
  HUB_URL: string;            // var: the hub the bridge dials
  WORKER_ORIGIN: string;      // var: this Worker's public origin
  HUB_SILENCE_LIMIT_MS?: string; // var: activity-expiry backstop (default 6 h)
  DRAIN_DEADLINE_MS?: string;    // var: drain deadline before a hard stop (default 30 s)
}

function positive(v: string | undefined, fallback: number): number {
  const n = Number(v);
  return Number.isFinite(n) && n > 0 ? n : fallback;
}

function config(env: Env): WorkerConfig {
  return {
    hubKey: env.HUB_KEY,
    hubUrl: env.HUB_URL,
    workerOrigin: env.WORKER_ORIGIN,
    drainDeadlineMs: positive(env.DRAIN_DEADLINE_MS, DEFAULT_DRAIN_DEADLINE_MS),
    hubSilenceLimitMs: positive(env.HUB_SILENCE_LIMIT_MS, DEFAULT_HUB_SILENCE_LIMIT_MS),
    stateKey: parseStateKey(env.STATE_KEY),
  };
}

export class RemoteBridge extends Container<Env> {
  // Activity expiry is checked at most every 30 min and at most one silence limit
  // after a start or a DO restart; the core decides (renew or backstop stop) and when
  // the next check is due. A field initializer: this.env is set by then, and the
  // library reads sleepAfter only after a microtask (container.js constructor).
  sleepAfter: string = baseSleepAfter(config(this.env).hubSilenceLimitMs);
  enableInternet = true;
  private cores = new Map<string, RemoteBridgeCore>();

  constructor(...args: ConstructorParameters<typeof Container<Env>>) {
    super(...args);
    // A restarted DO (rollout, eviction) has lost the in-memory activity timer, and the
    // library re-arms it with the base sleepAfter. Re-time it from the stored hub_seen_at,
    // so a hub already silent before the restart is still caught at its limit.
    this.ctx.blockConcurrencyWhile(async () => {
      const c = await this.hookCore();
      if (c === null) return;
      this.sleepAfter = `${Math.ceil((await c.nextActivityCheckMs()) / 1000)}s`;
      this.renewActivityTimeout();
    });
  }

  private core(owner: string): RemoteBridgeCore {
    let c = this.cores.get(owner);
    if (c) return c;
    const storage: Storage = {
      get: (k) => this.ctx.storage.get(k),
      put: (k, v) => this.ctx.storage.put(k, v),
      delete: (k) => this.ctx.storage.delete(k),
      list: async (prefix) => Array.from((await this.ctx.storage.list({ prefix })).keys()),
      transaction: (fn) => this.ctx.storage.transaction(async (txn) => fn({
        get: (k) => txn.get(k),
        put: (k, v) => txn.put(k, v),
        delete: (k) => txn.delete(k),
        list: async (prefix) => Array.from((await txn.list({ prefix })).keys()),
        transaction: () => Promise.reject(new Error('nested transaction')),
      })),
    };
    const container: ContainerControl = {
      running: async () => Boolean(this.ctx.container?.running),
      // Env per call only: never assigned to this.envVars, so it does not linger.
      start: (envVars) => this.start({ envVars }),
      // Signal directly: Container.stop() also runs syncPendingStoppedEvents, which
      // can call onStop from inside our stop operation.
      signalStop: async () => {
        if (this.ctx.container?.running) this.ctx.container.signal(15);
      },
      scheduleCheck: async (afterMs) => {
        await this.schedule(Math.ceil(afterMs / 1000), 'drainCheck');
      },
      destroy: () => super.destroy(),
    };
    c = new RemoteBridgeCore(owner, storage, container, config(this.env), cryptoRandom);
    this.cores.set(owner, c);
    return c;
  }

  /** The core for lifecycle hooks, which run with no hub request (also after a DO restart). */
  private async hookCore(): Promise<RemoteBridgeCore | null> {
    const owner = await resolveOwner(this.ctx.id.name, {
      get: (k) => this.ctx.storage.get(k), put: async () => {}, delete: async () => false,
      list: async () => [], transaction: () => Promise.reject(new Error('read-only')),
    });
    return owner === null ? null : this.core(owner);
  }

  // Without a known owner nothing of ours was ever started here; the library default
  // (stop) is the safe answer.
  override async onActivityExpired() {
    const c = await this.hookCore();
    if (c === null) {
      if (this.ctx.container?.running) await this.stop('SIGTERM');
      return;
    }
    const decision = await c.onActivityExpired();
    // The library renews with sleepAfter right after this hook returns: set it to when
    // the silence limit would pass, so a silent hub's container stops at the limit.
    this.sleepAfter = decision === 'renew'
      ? `${Math.ceil((await c.nextActivityCheckMs()) / 1000)}s`
      : baseSleepAfter(c.config.hubSilenceLimitMs);
    this.renewActivityTimeout();
  }

  // Exit, crash or rollout restart: the tokens of that start die with it. Hooks may
  // run inside one of our operations (the library calls them from start()/stop()),
  // so they only enqueue a settle and never wait on the core's queue.
  override async onStop() {
    (await this.hookCore())?.onContainerExit();
  }

  override async onError(_error: unknown) {
    console.error('remote-bridge: container error');
    (await this.hookCore())?.onContainerError();
  }

  /** Scheduled after a stop: enforce the drain deadline with no hub call needed. */
  async drainCheck() {
    await (await this.hookCore())?.settle();
  }

  async control(owner: string, op: ControlOp): Promise<OpResult> {
    await this.ctx.storage.put(OWNER_KEY, owner);
    const c = this.core(owner);
    switch (op) {
      case 'start': return c.start();
      case 'stop': return c.stop();
      case 'destroy': return c.destroy();
      case 'status': return c.status();
    }
  }

  async enrol(ticket: Ticket, code: string, pairSalt: string): Promise<OpResult> {
    await this.ctx.storage.put(OWNER_KEY, ticket.owner);
    return this.core(ticket.owner).enrol(ticket.nonce, ticket.exp, code, pairSalt);
  }

  // Not named `state`: Container keeps a private `state` it relies on internally.
  async stateOp(owner: string, op: StateOp, token: string, gen: number, body: Bytes): Promise<StateResult> {
    const c = this.core(owner);
    return op === 'get' ? c.stateGet(token) : c.statePut(token, gen, body);
  }
}

/** The owner's DO (what getContainer does: idFromName, so ctx.id.name is the owner). */
function stub(env: Env, owner: string): DurableObjectStub<RemoteBridge> {
  return env.REMOTE_BRIDGE.get(env.REMOTE_BRIDGE.idFromName(owner));
}

/** Read at most cap bytes of the body; null when it is larger (checked before and while reading). */
async function readCapped(req: Request, cap: number): Promise<Bytes | null> {
  const declared = Number(req.headers.get('content-length') ?? '0');
  if (Number.isFinite(declared) && declared > cap) return null;
  const buf = new Uint8Array(await req.arrayBuffer());
  return buf.length > cap ? null : buf;
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    const r = await handleRequest(
      req.method, url.pathname, req.headers.get('authorization'), env.HUB_KEY,
      (cap) => readCapped(req, cap),
      (owner, op) => stub(env, owner).control(owner, op),
      (owner, op, token, gen, body) => stub(env, owner).stateOp(owner, op, token, gen, body),
      {
        origin: req.headers.get('origin'),
        cfg: { hubKey: env.HUB_KEY, workerOrigin: env.WORKER_ORIGIN, uiOrigins: parseOrigins(env.UI_ORIGINS), ticketKey: await importTicketKey(env.HUB_TICKET_PUBLIC_KEY), now: Date.now },
        call: (ticket, code, salt) => stub(env, ticket.owner).enrol(ticket, code, salt),
      },
    );
    return toResponse(r);
  },
};
