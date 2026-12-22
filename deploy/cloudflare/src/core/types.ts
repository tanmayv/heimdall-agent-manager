// The small interfaces the Worker logic runs against, so it can be tested with node
// --test and in-memory fakes (Cloudflare Containers cannot run in miniflare). The
// thin adapter in ../index.ts implements them over Durable Object storage and the
// @cloudflare/containers Container class.

/** Durable Object storage, reduced to what the core uses. */
export interface Storage {
  get<T>(key: string): Promise<T | undefined>;
  put(key: string, value: unknown): Promise<void>;
  delete(key: string): Promise<boolean>;
  /** Keys with this prefix, sorted. */
  list(prefix: string): Promise<string[]>;
  /** Run fn atomically: every write in it commits, or none does. */
  transaction<T>(fn: (txn: Storage) => Promise<T>): Promise<T>;
}

/** The user's container. */
export interface ContainerControl {
  /** True while a container is running or starting (Cloudflare's own view). */
  running(): Promise<boolean>;
  /**
   * Start a container with this environment, for this start only. The adapter passes
   * it per call and never keeps it. Must only be called when running() is false:
   * @cloudflare/containers 0.3.7 ignores a start on a running container.
   */
  start(envVars: Record<string, string>): Promise<void>;
  /** Graceful stop: SIGTERM only. The bridge drains and saves state, then exits. */
  signalStop(): Promise<void>;
  /** Ask for a settle() call after this many ms (the drain deadline check). */
  scheduleCheck(afterMs: number): Promise<void>;
  /** Hard stop (SIGKILL). */
  destroy(): Promise<void>;
}

/** Worker configuration: secrets and fixed deploy values, never from a request. */
export interface WorkerConfig {
  /** Hub-only bearer key (Worker secret). */
  hubKey: string;
  /** Hub base URL the bridge dials (fixed in the deploy). */
  hubUrl: string;
  /** This Worker's public origin, for the container's state routes. */
  workerOrigin: string;
  /** After a stop, the state token stays valid until exit or this long (ms). */
  drainDeadlineMs: number;
  /** Activity expiry stops the container when the hub has been silent this long (ms). */
  hubSilenceLimitMs: number;
  /** STATE_KEY Worker secret: 32 bytes (64 hex). Null = state routes refuse (500). */
  stateKey: Uint8Array | null;
}

/** Bytes backed by an ArrayBuffer (what Web Crypto and Response accept). */
export type Bytes = Uint8Array<ArrayBuffer>;

export interface Random {
  bytes(n: number): Bytes;
}

export const cryptoRandom: Random = {
  bytes(n: number) {
    return crypto.getRandomValues(new Uint8Array(n));
  },
};

export const DEFAULT_DRAIN_DEADLINE_MS = 30_000;
export const DEFAULT_HUB_SILENCE_LIMIT_MS = 6 * 60 * 60 * 1000;
