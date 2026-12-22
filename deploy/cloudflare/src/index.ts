// Cloudflare adapter (C2.1): the per-user Durable Object + Container and the Worker
// entry. All decisions live in ./core (tested with node --test); this file only maps
// Cloudflare's APIs onto the core's interfaces. Pinned to @cloudflare/containers 0.3.7
// (the version the C0 spike measured). Type-checked by the C2.4 build (tsc and
// wrangler deploy --dry-run).
//
// Logging: never log request bodies, headers, keys or tokens.

import { Container, getContainer } from '@cloudflare/containers';
import { RemoteBridgeCore, type OpResult } from './core/bridge.ts';
import { handleControl, type ControlOp } from './core/router.ts';
import {
  cryptoRandom,
  DEFAULT_DRAIN_DEADLINE_MS,
  DEFAULT_HUB_SILENCE_LIMIT_MS,
  type ContainerControl,
  type Storage,
  type WorkerConfig,
} from './core/types.ts';

export interface Env {
  REMOTE_BRIDGE: DurableObjectNamespace<RemoteBridge>;
  HUB_KEY: string;            // secret: the hub's bearer key for control routes
  HUB_URL: string;            // var: the hub the bridge dials
  WORKER_ORIGIN: string;      // var: this Worker's public origin
  HUB_SILENCE_LIMIT_MS?: string; // var: activity-expiry backstop (default 6 h)
}

function config(env: Env): WorkerConfig {
  const silence = Number(env.HUB_SILENCE_LIMIT_MS);
  return {
    hubKey: env.HUB_KEY,
    hubUrl: env.HUB_URL,
    workerOrigin: env.WORKER_ORIGIN,
    drainDeadlineMs: DEFAULT_DRAIN_DEADLINE_MS,
    hubSilenceLimitMs: Number.isFinite(silence) && silence > 0 ? silence : DEFAULT_HUB_SILENCE_LIMIT_MS,
  };
}

export class RemoteBridge extends Container<Env> {
  // Activity expiry is checked every 30 min; the core decides (renew or backstop stop).
  sleepAfter = '30m';
  enableInternet = true;
  private cores = new Map<string, RemoteBridgeCore>();
  private ownerName: string | null = null;

  private core(owner: string): RemoteBridgeCore {
    let c = this.cores.get(owner);
    if (c) return c;
    const storage: Storage = {
      get: (k) => this.ctx.storage.get(k),
      put: (k, v) => this.ctx.storage.put(k, v),
      delete: (k) => this.ctx.storage.delete(k),
    };
    const container: ContainerControl = {
      running: async () => Boolean(this.ctx.container?.running),
      // Env per call only: never assigned to this.envVars, so it does not linger.
      start: (envVars) => this.start({ envVars }),
      signalStop: () => this.stop('SIGTERM'),
      destroy: () => super.destroy(),
    };
    c = new RemoteBridgeCore(owner, storage, container, config(this.env), cryptoRandom);
    this.cores.set(owner, c);
    this.ownerName = owner;
    return c;
  }

  override async onActivityExpired() {
    if (this.ownerName === null) return;
    if ((await this.core(this.ownerName).onActivityExpired()) === 'renew') this.renewActivityTimeout();
  }

  // Exit, crash or rollout restart: the tokens of that start die with it.
  override async onStop() {
    if (this.ownerName !== null) await this.core(this.ownerName).onContainerExit();
  }

  override onError(_error: unknown) {
    console.error('remote-bridge: container error');
    if (this.ownerName !== null) return this.core(this.ownerName).onContainerExit();
  }

  async control(owner: string, op: ControlOp): Promise<OpResult> {
    const c = this.core(owner);
    switch (op) {
      case 'start': return c.start();
      case 'stop': return c.stop();
      case 'destroy': return c.destroy();
      case 'status': return c.status();
    }
  }
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    const r = await handleControl(req.method, url.pathname, req.headers.get('authorization'), env.HUB_KEY, (owner, op) =>
      getContainer(env.REMOTE_BRIDGE, owner).control(owner, op),
    );
    return Response.json(r.body, { status: r.status });
  },
};
