// Attention deck: attention_changed names the changed cards, so a change costs
// one small read (GET /attention/changes) that patches every attention list and
// count in the cache. A full refetch replaces it whenever continuity is in doubt:
// a list older than the event's start (a gap), another hub process, an event
// without a card list (an older hub, or too many changes), a failed read, or a
// list that does not add up to its counts afterwards. A reconnect refetches
// everything (resyncAfterReconnect).
//
// A patch brings an entry to the EVENT's version, never the read's. The read names
// the hub's newest version, but it fetched only the event's cards: a card changed
// in between has an event of its own still to come, which must find work to do.
import { cookieJsonFetch } from './cookieFetch';
import { heimdallApi } from './heimdallApi';
import {
  announceAttentionVersion, attentionApi, forgetAttentionVersion, normalizeAttentionCounts, normalizeAttentionItems,
  type AttentionCounts, type AttentionOrder, type AttentionPageArgs, type AttentionRange, type AttentionResult, type AttentionSummary, type AttentionWireItem,
} from './endpoints/attention';

/** One user action can produce a few events; a burst becomes one read. */
export const ATTENTION_REFETCH_COALESCE_MS = 300;
/** The hub's limits (attention_debouncer.odin, card_attention_changes.odin). */
const MAX_CARDS = 20;
const MAX_SCOPES = 8;

type Change = { epoch: string; from: number; version: number; kinds: Map<string, string> };
type Scope = { since: AttentionRange; chainId?: string; instanceId?: string };
type View = { counts: AttentionCounts; ids: Set<string> };
type Entry = { kind: 'list'; args: AttentionPageArgs; data: AttentionResult } | { kind: 'summary'; args: { since: AttentionRange }; data: AttentionSummary };

let queued: Change | 'full' | null = null;
let timer: ReturnType<typeof setTimeout> | null = null;
let busy = false;
let generation = 0;

/** Drops queued changes: the caller refetches everything (reconnect, API reset). */
export function resetAttentionChanges(): void {
  if (timer) clearTimeout(timer);
  timer = null;
  queued = null;
  generation += 1;
  forgetAttentionVersion();
}

function parseChange(payload: any): Change | null {
  const { epoch, from, version, cards } = payload ?? {};
  if (typeof epoch !== 'string' || !epoch || !Number.isSafeInteger(from) || !Number.isSafeInteger(version) || from < 0 || version <= from) return null;
  announceAttentionVersion(epoch, version);
  if (!Array.isArray(cards) || cards.length === 0 || cards.some((c) => typeof c?.card_id !== 'string' || typeof c.kind !== 'string')) return null;
  return { epoch, from, version, kinds: new Map(cards.map((c) => [c.card_id, c.kind])) };
}

function merge(a: Change | 'full' | null, b: Change | null): Change | 'full' {
  if (!b || a === 'full') return 'full';
  if (!a) return b;
  // Events of one hub process are contiguous; anything else is a gap.
  if (a.epoch !== b.epoch || a.version !== b.from) return 'full';
  const kinds = new Map([...a.kinds, ...b.kinds]);
  return kinds.size > MAX_CARDS ? 'full' : { epoch: a.epoch, from: a.from, version: b.version, kinds };
}

export function queueAttentionChange(dispatch: any, payload: any): void {
  queued = merge(queued, parseChange(payload));
  arm(dispatch);
}

function arm(dispatch: any): void {
  if (!timer) timer = setTimeout(() => { timer = null; void flush(dispatch); }, ATTENTION_REFETCH_COALESCE_MS);
}

async function flush(dispatch: any): Promise<void> {
  // One read at a time, so an older answer never lands on a newer one.
  if (busy || !queued) return;
  const change = queued;
  const started = generation;
  queued = null;
  busy = true;
  let patched = false;
  try {
    patched = change !== 'full' && await dispatch(applyChange(change, started));
  } catch {
    patched = false;
  } finally {
    busy = false;
  }
  if (!patched && started === generation) dispatch(heimdallApi.util.invalidateTags([{ type: 'Attention', id: 'ALL' }]));
  if (queued) arm(dispatch);
}

/** Every cached attention list and count. Older continuation reads are not lists. */
function cachedEntries(state: any): Entry[] {
  const out: Entry[] = [];
  for (const q of Object.values<any>(state?.[heimdallApi.reducerPath]?.queries ?? {})) {
    if (!q?.data) continue;
    if (q.endpointName === 'getAttentionSummary') out.push({ kind: 'summary', args: q.originalArgs, data: q.data });
    if (q.endpointName === 'getAttention' && q.originalArgs?.view === 'light' && !q.originalArgs.cursor) out.push({ kind: 'list', args: q.originalArgs, data: q.data });
  }
  return out;
}

const scopeOf = (entry: Entry): Scope => entry.kind === 'summary' ? { since: entry.args.since } : { since: entry.args.since, chainId: entry.args.chainId, instanceId: entry.args.instanceId };
const scopeKey = (s: Scope) => `${s.since}~${s.chainId ?? ''}~${s.instanceId ?? ''}`;

/** False when the change cannot be patched in and everything must be refetched. */
function applyChange(change: Change, started: number) {
  return async (dispatch: any, getState: () => any): Promise<boolean> => {
    // Full-detail reads (the chat's permission prompts, ticket placement) are not patched.
    dispatch(heimdallApi.util.invalidateTags([...new Set([...change.kinds.values(), 'any'])].map((kind) => ({ type: 'Attention' as const, id: `DETAIL:${kind}` }))));
    const continuous = (data: AttentionSummary) => data.epoch === change.epoch && data.version !== undefined && data.version >= change.from;
    const entries = cachedEntries(getState());
    if (!entries.every(({ data }) => continuous(data))) return false;
    const stale = entries.filter(({ data }) => data.version! < change.version);
    if (!stale.length) return true;
    const scopes = [...new Map(stale.map((entry) => [scopeKey(scopeOf(entry)), scopeOf(entry)])).keys()];
    if (scopes.length > MAX_SCOPES) return false;
    const ids = stale.some((entry) => entry.kind === 'list') ? [...change.kinds.keys()] : [];
    const params = new URLSearchParams({ card_ids: ids.join(','), scopes: scopes.join(',') });
    const raw = await cookieJsonFetch(`/attention/changes?${params.toString()}`);
    if (started !== generation) return true;
    if (raw?.epoch !== change.epoch || !(raw.version >= change.version) || !Array.isArray(raw.views) || raw.views.length !== scopes.length) return false;
    const items = normalizeAttentionItems(raw.items, true);
    const views = new Map<string, View>(scopes.map((key, i) => [key, { counts: normalizeAttentionCounts(raw.views[i].counts), ids: new Set<string>(raw.views[i].card_ids) }]));

    // The counts are the read's, so they match the list only if nothing else changed.
    const exact = raw.version === change.version;
    let consistent = true;
    const readAt = Date.now();
    for (const entry of cachedEntries(getState())) {
      // Already covers the event (a refetch landed meanwhile): never moved back.
      if (entry.data.epoch === change.epoch && entry.data.version! >= change.version) continue;
      const view = views.get(scopeKey(scopeOf(entry)));
      if (!view || !continuous(entry.data)) { consistent = false; continue; }
      if (entry.kind === 'summary') {
        dispatch(attentionApi.util.updateQueryData('getAttentionSummary', entry.args, (old) => ({ ...old, counts: view.counts, version: change.version })));
        continue;
      }
      const next = { ...patchAttentionList(entry.data, entry.args.kind, new Set(ids), items, view), version: change.version, revision: raw.revision, readAt };
      dispatch(attentionApi.util.updateQueryData('getAttention', entry.args, () => next));
      if (exact) consistent = consistent && addsUp(next, entry.args.kind);
    }
    return consistent;
  };
}

function compareOrder(a: AttentionOrder, b: AttentionOrder): number {
  for (const i of [0, 1, 2] as const) {
    if (a[i] < b[i]) return -1;
    if (a[i] > b[i]) return 1;
  }
  return 0;
}

const itemOrder = (item: AttentionWireItem): AttentionOrder => [item.order?.[0] ?? 0, item.order?.[1] ?? '', item.card_id];

/** The hub's membership rule for one list (ATTENTION_PAGE_SQL). */
function inList(kind: AttentionPageArgs['kind'], item: AttentionWireItem): boolean {
  const rank = item.order?.[0] ?? 0;
  if (rank === 4) return kind === 'assigned';
  return kind === undefined || kind === item.kind;
}

/** Replaces, adds, moves or removes the changed cards of one loaded list. */
export function patchAttentionList(data: AttentionResult, kind: AttentionPageArgs['kind'], changed: Set<string>, items: AttentionWireItem[], view: View): AttentionResult {
  const next = data.items.filter((item) => !changed.has(item.card_id));
  for (const item of items) {
    if (!view.ids.has(item.card_id) || !inList(kind, item)) continue;
    // Beyond the loaded pages: the page that holds it brings it.
    if (data.nextCursor && (!data.after || compareOrder(itemOrder(item), data.after) > 0)) continue;
    const at = next.findIndex((other) => compareOrder(itemOrder(other), itemOrder(item)) > 0);
    next.splice(at < 0 ? next.length : at, 0, item);
  }
  return { ...data, counts: view.counts, items: next };
}

/** A completely loaded list holds exactly the cards its counts cover. */
function addsUp({ items, counts, nextCursor }: AttentionResult, kind: AttentionPageArgs['kind']): boolean {
  const expected = kind === undefined ? counts.total : counts[kind] ?? 0;
  return nextCursor ? items.length <= expected : items.length === expected;
}
