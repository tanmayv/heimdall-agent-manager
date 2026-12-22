// Shared in-memory fakes for the Worker core tests.
import type { Storage } from '../src/core/types.ts';

export type MemStorage = Storage & { map: Map<string, unknown>; failPutsAfter: number | null; puts: number };

/**
 * In-memory DO storage with an atomic transaction (snapshot and restore on throw) and
 * failure injection: when failPutsAfter is n, the (n+1)th put throws.
 */
export function memStorage(): MemStorage {
  const m = new Map<string, unknown>();
  const s: MemStorage = {
    map: m,
    failPutsAfter: null,
    puts: 0,
    async get<T>(k: string) { return m.get(k) as T | undefined; },
    async put(k: string, v: unknown) {
      if (s.failPutsAfter !== null && s.puts >= s.failPutsAfter) throw new Error('injected storage failure');
      s.puts++;
      m.set(k, v);
    },
    async delete(k: string) { return m.delete(k); },
    async list(prefix: string) { return [...m.keys()].filter((k) => k.startsWith(prefix)).sort(); },
    async transaction<T>(fn: (txn: Storage) => Promise<T>): Promise<T> {
      const snapshot = new Map(m);
      try {
        return await fn(s);
      } catch (e) {
        m.clear();
        for (const [k, v] of snapshot) m.set(k, v);
        throw e;
      }
    },
  };
  return s;
}

export const TEST_STATE_KEY: Uint8Array<ArrayBuffer> = new Uint8Array(32).fill(7);
