// The small interfaces the Worker logic runs against, so it can be tested with node
// --test and in-memory fakes (Cloudflare Containers cannot run in miniflare). The
// thin adapter in ../index.ts implements them over Durable Object storage and the
// @cloudflare/containers Container class.

/** Durable Object storage, reduced to what the core uses. */
export interface Storage {
  get<T>(key: string): Promise<T | undefined>;
  put(key: string, value: unknown): Promise<void>;
  delete(key: string): Promise<boolean>;
}

/** The user's container. env is applied at start only. */
export interface ContainerControl {
  start(envVars: Record<string, string>): Promise<void>;
  /** Graceful stop (SIGTERM; the bridge drains and saves state). */
  stop(): Promise<void>;
  /** Hard stop (SIGKILL). */
  destroy(): Promise<void>;
  /** Cloudflare's container state, for status only. */
  state(): Promise<string>;
}

/** Worker configuration: secrets and fixed deploy values, never from a request. */
export interface WorkerConfig {
  /** Hub-only bearer key (Worker secret). */
  hubKey: string;
  /** Hub base URL the bridge dials (fixed in the deploy). */
  hubUrl: string;
  /** This Worker's public origin, for the container's state routes. */
  workerOrigin: string;
}

export interface Random {
  bytes(n: number): Uint8Array;
}

export const cryptoRandom: Random = {
  bytes(n: number) {
    return crypto.getRandomValues(new Uint8Array(n));
  },
};
