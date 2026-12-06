// Shared reconnect backoff for the UI's WebSocket clients.
//
// Bounded exponential growth (base, 2x base, 4x base, ... capped at max) with
// "equal jitter": each delay is the ceiling minus up to half of it, so the delay
// always lies in [ceiling / 2, ceiling]. The jitter keeps many tabs from
// reconnecting in lockstep after a Hub restart, and the growth keeps a client
// from feeding Firefox's own per-host WebSocket reconnect delay
// (network.websocket.delay-failed-reconnects) with rapid failed upgrades.
//
// `random` is injectable for deterministic tests: 0 gives exactly the ceiling.
// Caps on the number of attempts, grace periods and resets on a protocol-ready
// frame stay with each client; this only answers "how long until attempt n".

export interface ReconnectBackoff {
  /** First delay ceiling, in ms. */
  baseMs: number;
  /** Largest delay ceiling, in ms. */
  maxMs: number;
}

export function reconnectBackoffMs(attempt: number, { baseMs, maxMs }: ReconnectBackoff, random: () => number = Math.random): number {
  // Clamp the exponent so a long outage cannot overflow to Infinity.
  const exponent = Math.min(Math.max(0, Math.floor(attempt) || 0), 30);
  const ceiling = Math.min(maxMs, baseMs * 2 ** exponent);
  const jitter = Math.min(Math.max(Number(random()) || 0, 0), 1);
  return Math.round(ceiling * (1 - jitter / 2));
}
