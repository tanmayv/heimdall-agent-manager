// Cloudflare adapter (C2.1): the per-user Durable Object + Container and the Worker
// entry. All decisions live in ./core (tested with node --test); this file only maps
// Cloudflare's APIs onto the core's interfaces. Pinned to @cloudflare/containers 0.3.7
// (the version the C0 spike measured).
//
// Logging: never log request bodies, headers, keys or tokens.

import { Container, getContainer } from '@cloudflare/containers';
import { RemoteBridgeCore } from './core/bridge.ts';
import { routeControl } from './core/router.ts';
import { cryptoRandom, type ContainerControl, type Storage, type WorkerConfig } from './core/types.ts';

export interface Env {
  REMOTE_BRIDGE: DurableObjectNamespace<RemoteBridge>;
  HUB_KEY: string;       // secret: the hub's bearer key for control routes
  HUB_URL: string;       // var: the hub the bridge dials
  WORKER_ORIGIN: string; // var: this Worker's public origin
}

function config(env: Env): WorkerConfig {
  return { hubKey: env.HUB_KEY, hubUrl: env.HUB_URL, workerOrigin: env.WORKER_ORIGIN };
}

export class RemoteBridge extends Container<Env> {
  // Long enough that the hub's idle decision (C5) always comes first.
  sleepAfter = '24h';
  enableInternet = true;

  private core(owner: string): RemoteBridgeCore {
    const storage: Storage = {
      get: (k) => this.ctx.storage.get(k),
      put: (k, v) => this.ctx.storage.put(k, v),
      delete: (k) => this.ctx.storage.delete(k),
    };
    const container: ContainerControl = {
      start: (envVars) => this.start({ envVars }),
      stop: () => this.stop(),
      destroy: () => this.destroy(),
      state: async () => String((await this.getState())?.status ?? 'unknown'),
    };
    return new RemoteBridgeCore(owner, storage, container, config(this.env), cryptoRandom);
  }

  // The hub decides idleness (C0 change 4): expiry only renews.
  override async onActivityExpired() {
    this.renewActivityTimeout();
  }

  async control(owner: string, op: 'start' | 'stop' | 'destroy' | 'status'): Promise<unknown> {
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
    const route = routeControl(req.method, url.pathname, req.headers.get('authorization'), env.HUB_KEY);
    if (route.kind === 'refuse') return Response.json({ error: route.error }, { status: route.status });
    const stub = getContainer(env.REMOTE_BRIDGE, route.owner);
    return Response.json(await stub.control(route.owner, route.op));
  },
};
