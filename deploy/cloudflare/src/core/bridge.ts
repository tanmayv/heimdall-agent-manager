// The per-user Durable Object's control logic (C2.1): start, stop, destroy, status.
//
// - Start mints a fresh per-start token (32 random bytes, hex), stores it, and starts
//   the container with an environment built ONLY from fixed configuration and that
//   token. Nothing from the request body reaches the container. Every name has the
//   HEIMDALL_ prefix, which ham-bridge strips from agent environments (C0 change 7).
// - Stop clears the token (a stopped container's token is dead) and stops gracefully.
// - Destroy hard-stops and deletes OUR keys only: never storage.deleteAll() on a live
//   Container DO (C0 change 5).
// - Status reports the container state and whether a start token is live; no secret.
// - Activity expiry never stops the container: the hub decides idleness (C0 change 4).

import { constantTimeEqual } from './auth.ts';
import type { ContainerControl, Random, Storage, WorkerConfig } from './types.ts';

/** Storage keys this object owns (destroy deletes exactly these). */
export const OWN_KEYS = ['start_token', 'started_at'] as const;

const toHex = (b: Uint8Array) => Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');

export interface StatusView {
  state: string;
  start_token_live: boolean;
  started_at: number | null;
}

export class RemoteBridgeCore {
  readonly owner: string;
  readonly storage: Storage;
  readonly container: ContainerControl;
  readonly config: WorkerConfig;
  readonly random: Random;
  readonly now: () => number;

  constructor(owner: string, storage: Storage, container: ContainerControl, config: WorkerConfig, random: Random, now: () => number = Date.now) {
    this.owner = owner;
    this.storage = storage;
    this.container = container;
    this.config = config;
    this.random = random;
    this.now = now;
  }

  /** The container environment. Fixed names, fixed sources; all HEIMDALL_*. */
  containerEnv(startToken: string): Record<string, string> {
    return {
      HEIMDALL_REMOTE_OWNER: this.owner,
      HEIMDALL_HUB_URL: this.config.hubUrl,
      HEIMDALL_STATE_URL: `${this.config.workerOrigin}/v1/c/${encodeURIComponent(this.owner)}/state`,
      HEIMDALL_START_TOKEN: startToken,
    };
  }

  async start(): Promise<{ ok: true }> {
    const token = toHex(this.random.bytes(32));
    await this.storage.put('start_token', token);
    await this.storage.put('started_at', this.now());
    await this.container.start(this.containerEnv(token));
    return { ok: true };
  }

  async stop(): Promise<{ ok: true }> {
    await this.storage.delete('start_token');
    await this.container.stop();
    return { ok: true };
  }

  async destroy(): Promise<{ ok: true }> {
    await this.container.destroy();
    for (const k of OWN_KEYS) await this.storage.delete(k);
    return { ok: true };
  }

  async status(): Promise<StatusView> {
    const token = await this.storage.get<string>('start_token');
    const started = await this.storage.get<number>('started_at');
    return { state: await this.container.state(), start_token_live: Boolean(token), started_at: started ?? null };
  }

  /** The per-start token check for container-originated routes (C2.2 uses it). */
  async startTokenOk(presented: string | null): Promise<boolean> {
    const live = await this.storage.get<string>('start_token');
    return Boolean(live) && presented !== null && constantTimeEqual(presented, live as string);
  }

  /** Activity expiry: always renew; idleness is the hub's decision. */
  onActivityExpired(): 'renew' {
    return 'renew';
  }
}
