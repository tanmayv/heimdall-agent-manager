// The bridge's state store (C2.2; plan rev 3 §2.3). Called by RemoteBridgeCore inside
// its serialized queue, after the state token was checked.
//
// Layout (DO storage keys):
//   hi            highest generation ever committed; never decreases (destroy keeps it)
//   hi_at_enrol   hi at the last enrolment (C2.3 writes it; state_lost is scoped by it)
//   cur, prev     the current and the previous generation (0 = none)
//   good          the last good generation (last committed or last served)
//   g/<g>/m       sealed manifest {g, n, length, mac}, AAD owner|g|manifest
//   g/<g>/c/<i>   sealed chunk i of n (<= 512 KiB), AAD owner|g|i|n
//   enrolled, state_lost, last_restore    flags read by status
//   secret        the 32-byte state secret, sealed, AAD owner|secret
//
// A generation is complete when its manifest opens, exactly n chunks exist and open,
// and the joined plaintext matches length and mac. A PUT is one transaction with the
// pointers written last, so a failed PUT leaves cur/prev untouched.

import { macHex, open, seal, type OwnerKeys } from './crypto.ts';
import type { Random, Storage } from './types.ts';

export const CHUNK_BYTES = 512 * 1024;
export const STATE_CAP_BYTES = 8 * 1024 * 1024;

/** Keys the state store owns; destroy deletes these (and every g/ key) but keeps hi. */
export const STATE_KEYS = ['hi_at_enrol', 'cur', 'prev', 'good', 'enrolled', 'state_lost', 'last_restore', 'secret'] as const;

export interface StateResult {
  status: number;
  body: Record<string, unknown>;
  bytes?: Uint8Array;
  headers?: Record<string, string>;
}

interface Manifest {
  g: number;
  n: number;
  length: number;
  mac: string;
}

const utf8 = new TextEncoder();
const text = new TextDecoder();

export class StateStore {
  readonly owner: string;
  readonly storage: Storage;
  readonly keys: OwnerKeys;
  readonly random: Random;

  constructor(owner: string, storage: Storage, keys: OwnerKeys, random: Random) {
    this.owner = owner;
    this.storage = storage;
    this.keys = keys;
    this.random = random;
  }

  private nonce(): Uint8Array {
    return this.random.bytes(12);
  }

  private async num(key: string): Promise<number> {
    return (await this.storage.get<number>(key)) ?? 0;
  }

  /** The plaintext of generation g if it is complete, else null. */
  private async load(g: number, s: Storage = this.storage): Promise<{ bytes: Uint8Array; mac: string } | null> {
    if (g <= 0) return null;
    const raw = await open(this.keys, await s.get(`g/${g}/m`), `${this.owner}|${g}|manifest`);
    if (!raw) return null;
    let m: Manifest;
    try {
      m = JSON.parse(text.decode(raw)) as Manifest;
    } catch {
      return null;
    }
    if (m.g !== g || !Number.isInteger(m.n) || m.n < 1 || m.length < 0 || m.length > STATE_CAP_BYTES) return null;
    const present = await s.list(`g/${g}/c/`);
    if (present.length !== m.n) return null; // missing or extra chunks
    const out = new Uint8Array(m.length);
    let at = 0;
    for (let i = 0; i < m.n; i++) {
      const chunk = await open(this.keys, await s.get(`g/${g}/c/${i}`), `${this.owner}|${g}|${i}|${m.n}`);
      if (!chunk || at + chunk.length > m.length) return null;
      out.set(chunk, at);
      at += chunk.length;
    }
    if (at !== m.length || (await macHex(this.keys, out)) !== m.mac) return null;
    return { bytes: out, mac: m.mac };
  }

  private async deleteGeneration(s: Storage, g: number): Promise<void> {
    for (const k of await s.list(`g/${g}/`)) await s.delete(k);
  }

  /** PUT /v1/c/<owner>/state/<gen>: commit generation gen (must be hi + 1). */
  async put(gen: number, body: Uint8Array): Promise<StateResult> {
    if (body.length > STATE_CAP_BYTES) return { status: 413, body: { error: 'too_large', cap: STATE_CAP_BYTES } };
    if (!Number.isSafeInteger(gen) || gen < 1) return { status: 400, body: { error: 'bad_generation' } };
    const hi = await this.num('hi');
    const mac = await macHex(this.keys, body);
    if (gen === hi && hi > 0) {
      // A retried PUT whose response was lost: same content is a success.
      const cur = await this.load(hi);
      if (cur && cur.mac === mac) return { status: 200, body: { generation: hi, repeated: true } };
      return { status: 409, body: { error: 'generation_conflict', current: hi } };
    }
    if (gen !== hi + 1) return { status: 409, body: { error: 'generation_conflict', current: hi } };
    const n = Math.max(1, Math.ceil(body.length / CHUNK_BYTES));
    const sealed: Uint8Array[] = [];
    for (let i = 0; i < n; i++) {
      sealed.push(await seal(this.keys, body.subarray(i * CHUNK_BYTES, Math.min(body.length, (i + 1) * CHUNK_BYTES)), `${this.owner}|${gen}|${i}|${n}`, this.nonce()));
    }
    const manifest = await seal(this.keys, utf8.encode(JSON.stringify({ g: gen, n, length: body.length, mac } satisfies Manifest)), `${this.owner}|${gen}|manifest`, this.nonce());
    await this.storage.transaction(async (txn) => {
      const good = (await txn.get<number>('good')) ?? 0;
      const cur = (await txn.get<number>('cur')) ?? 0;
      const previous = good > 0 ? good : cur;
      for (let i = 0; i < n; i++) await txn.put(`g/${gen}/c/${i}`, sealed[i]);
      await txn.put(`g/${gen}/m`, manifest);
      // Keep only the new generation and the previous (last good) one.
      for (const k of await txn.list('g/')) {
        const g = Number(k.split('/')[1]);
        if (g !== gen && g !== previous) await txn.delete(k);
      }
      // Pointers last.
      await txn.put('prev', previous);
      await txn.put('cur', gen);
      await txn.put('good', gen);
      await txn.put('hi', gen);
    });
    return { status: 200, body: { generation: gen, repeated: false } };
  }

  /** GET /v1/c/<owner>/state: the newest complete generation of cur and prev. */
  async get(): Promise<StateResult> {
    const hi = await this.num('hi');
    const next = String(hi + 1);
    const cur = await this.num('cur');
    const prev = await this.num('prev');
    for (const [g, kind] of [[cur, 'normal'], [prev, 'fallback']] as const) {
      if (g <= 0 || (kind === 'fallback' && g === cur)) continue;
      const got = await this.load(g);
      if (!got) continue;
      await this.storage.put('last_restore', kind);
      await this.storage.put('good', g);
      return { status: 200, body: {}, bytes: got.bytes, headers: { 'X-Heimdall-Generation': String(g), 'X-Heimdall-Next-Generation': next } };
    }
    if (cur <= 0 && prev <= 0) return { status: 404, body: { error: 'no_state' }, headers: { 'X-Heimdall-Next-Generation': next } };
    await this.markLostIfDue(hi);
    return { status: 410, body: { error: 'state_lost' }, headers: { 'X-Heimdall-Next-Generation': next } };
  }

  /** Status check: set the sticky state_lost flag when due (decrypts at most two generations). */
  async checkLost(): Promise<void> {
    if (await this.storage.get<boolean>('state_lost')) return;
    const hi = await this.num('hi');
    if (!(await this.storage.get<boolean>('enrolled')) || hi <= (await this.num('hi_at_enrol'))) return;
    const cur = await this.num('cur');
    const prev = await this.num('prev');
    if ((await this.load(cur)) || (await this.load(prev))) return;
    await this.markLostIfDue(hi);
  }

  /** state_lost is scoped to the current enrolment: only when it committed a generation. */
  private async markLostIfDue(hi: number): Promise<void> {
    if (!(await this.storage.get<boolean>('enrolled'))) return;
    if (hi <= (await this.num('hi_at_enrol'))) return;
    await this.storage.put('state_lost', true);
  }

  /** The 32-byte state secret (C3's split key), drawn once and stored sealed. */
  async secret(): Promise<Uint8Array> {
    const aad = `${this.owner}|secret`;
    const have = await open(this.keys, await this.storage.get('secret'), aad);
    if (have && have.length === 32) return have;
    const fresh = this.random.bytes(32);
    await this.storage.put('secret', await seal(this.keys, fresh, aad, this.nonce()));
    return fresh;
  }

  /** Destroy: every state key and generation, but hi (generation numbers are never reused). */
  async destroy(): Promise<void> {
    for (const k of await this.storage.list('g/')) await this.storage.delete(k);
    for (const k of STATE_KEYS) await this.storage.delete(k);
  }
}
