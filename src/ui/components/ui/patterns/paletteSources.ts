/**
 * Pure logic for the command palette's three result sources (REQ-SEARCH-PALETTE-UI-2):
 * local commands, Hub search (`GET /api/v1/search`) and owner recall (op `recall`
 * on the sealed bridge search relay). Kept free of React so it is unit-tested
 * with the Node test runner.
 */
import type { IconName } from '../primitives';
import type { PaletteAction } from './commandPaletteLogic.ts';
import { matchesQuery } from './commandPaletteLogic.ts';
import type { PaletteRecallItem } from '../../../utils/taskChainSearch.ts';

export type PaletteCategory = 'all' | 'commands' | 'search' | 'recall';
export const PALETTE_CATEGORIES: readonly { id: PaletteCategory; label: string }[] = [
  { id: 'all', label: 'All' },
  { id: 'commands', label: 'Commands' },
  { id: 'search', label: 'Search' },
  { id: 'recall', label: 'Recall' },
];

/** Tab / Shift+Tab move between categories, wrapping. */
export function nextCategory(current: PaletteCategory, direction: 1 | -1): PaletteCategory {
  const ids = PALETTE_CATEGORIES.map((c) => c.id);
  const at = Math.max(0, ids.indexOf(current));
  return ids[(at + direction + ids.length) % ids.length];
}

/** How many of each source the All tab shows before "All N results". */
export const ALL_TAB_LIMITS = { commands: 3, search: 4 } as const;
export const SEARCH_DEBOUNCE_MS = 150;
/**
 * Recall is slow (it ranks on the bridge, sometimes with embeddings), so it waits
 * for a real pause in typing and starts at three characters. See createRecallScheduler.
 */
export const RECALL_DEBOUNCE_MS = 500;
export const RECALL_MIN_CHARS = 3;
/** How long a finished recall answer is reused for the same query, scope and owner. */
export const RECALL_CACHE_TTL_MS = 60_000;
export const RECALL_CACHE_SIZE = 32;
export const SEARCH_LIMIT = 20;
export const RECALL_LIMIT = 10;

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

export type PaletteCommand = {
  key: string;
  kind: 'navigate' | 'action';
  label: string;
  hint?: string;
  badge?: string;
  icon?: IconName;
  route?: string;
  actionId?: string;
};

/** Navigate entries then actions, filtered by label and hint. An empty query keeps all. */
export function filterPaletteCommands(
  query: string,
  nav: readonly { label: string; icon: IconName; route: string }[],
  actions: readonly PaletteAction[],
): PaletteCommand[] {
  const q = query.trim();
  const out: PaletteCommand[] = [];
  for (const item of nav) {
    if (q && !matchesQuery(item.label, q)) continue;
    out.push({ key: `nav:${item.route}`, kind: 'navigate', label: item.label, icon: item.icon, route: item.route, hint: 'Go to page' });
  }
  for (const action of actions) {
    if (q && !matchesQuery(action.label, q) && !(action.hint && matchesQuery(action.hint, q))) continue;
    out.push({ key: `action:${action.id}`, kind: 'action', label: action.label, hint: action.hint, badge: action.badge, icon: action.icon, route: action.route, actionId: action.id });
  }
  return out;
}

// ---------------------------------------------------------------------------
// Hub search
// ---------------------------------------------------------------------------

/** The Hub's group order (search_handlers.odin SEARCH_RESPONSE_TYPE_ORDER). */
export const SEARCH_TYPE_ORDER = ['conversation', 'message', 'agent', 'agent_instance', 'task-chain', 'task', 'comment', 'project', 'artifact', 'memory', 'skill'] as const;
export type SearchType = (typeof SEARCH_TYPE_ORDER)[number];

export const SEARCH_TYPE_LABELS: Record<SearchType, { one: string; many: string; icon: IconName }> = {
  conversation: { one: 'Conversation', many: 'Conversations', icon: 'chat' },
  message: { one: 'Message', many: 'Messages', icon: 'chat' },
  agent: { one: 'Agent', many: 'Agents', icon: 'bot' },
  agent_instance: { one: 'Instance', many: 'Instances', icon: 'bot' },
  'task-chain': { one: 'Task chain', many: 'Task chains', icon: 'tasks' },
  task: { one: 'Task', many: 'Tasks', icon: 'tasks' },
  comment: { one: 'Comment', many: 'Comments', icon: 'chat' },
  project: { one: 'Project', many: 'Projects', icon: 'grid' },
  artifact: { one: 'Artifact', many: 'Artifacts', icon: 'file' },
  memory: { one: 'Memory', many: 'Memory', icon: 'spark' },
  skill: { one: 'Skill', many: 'Skills', icon: 'layers' },
};

export type PaletteSearchHit = {
  type: SearchType;
  id: string;
  label: string;
  sublabel: string;
  preview: string;
  matchedField: string;
  route: string;
  parent: { id: string; type: string } | null;
  /** Messages only: 1-based place in the conversation's visible timeline. */
  position?: number;
  total?: number;
};

function isSearchType(value: string): value is SearchType {
  return (SEARCH_TYPE_ORDER as readonly string[]).includes(value);
}

/** Flatten `{ groups: [{ type, hits }] }` into hits, in the Hub's group order. Unknown types are dropped. */
export function parseSearchGroups(body: any): PaletteSearchHit[] {
  const data = body?.data ?? body;
  const groups = Array.isArray(data?.groups) ? data.groups : [];
  const out: PaletteSearchHit[] = [];
  for (const type of SEARCH_TYPE_ORDER) {
    for (const group of groups) {
      if (String(group?.type || '') !== type || !Array.isArray(group?.hits)) continue;
      for (const raw of group.hits) {
        const id = String(raw?.id || '');
        if (!id) continue;
        const parent = raw?.parent && typeof raw.parent === 'object' ? { id: String(raw.parent.id || ''), type: String(raw.parent.type || '') } : null;
        const hit: PaletteSearchHit = {
          type, id,
          label: String(raw?.label || ''),
          sublabel: String(raw?.sublabel || ''),
          preview: String(raw?.preview || ''),
          matchedField: String(raw?.matched_field || ''),
          route: String(raw?.route || ''),
          parent,
        };
        if (type === 'message') {
          const position = Number(raw?.conversation_position);
          const total = Number(raw?.conversation_total);
          if (Number.isFinite(position) && position > 0) hit.position = position;
          if (Number.isFinite(total) && total > 0) hit.total = total;
        }
        out.push(hit);
      }
    }
  }
  return out;
}

/** Types present in a result set, in Hub order, with counts: the Search tab's chips. */
export function searchTypeCounts(hits: readonly PaletteSearchHit[]): { type: SearchType; count: number }[] {
  return SEARCH_TYPE_ORDER
    .map((type) => ({ type, count: hits.filter((hit) => hit.type === type).length }))
    .filter((entry) => entry.count > 0);
}

/** The matched-field word shown beside a hit. */
export function matchedFieldLabel(field: string): string {
  switch (field) {
    case 'id': return 'ID';
    case '': return '';
    default: return field.charAt(0).toUpperCase() + field.slice(1).replace(/_/g, ' ');
  }
}

/**
 * The UI route for a hit. The Hub's routes predate some pages (projects and
 * memory moved out of settings), so those are rebuilt from the id. A message
 * opens its conversation scrolled to it (`?msg=`).
 */
export function searchHitRoute(hit: PaletteSearchHit): string {
  const enc = encodeURIComponent;
  switch (hit.type) {
    case 'project': return `/projects/${enc(hit.id)}`;
    case 'memory': return `/memory/${enc(hit.id)}`;
    case 'message': return hit.route ? `${hit.route}?msg=${enc(hit.id)}` : '';
    default: return hit.route;
  }
}

/** Split text around the first case-insensitive match of the query, for a highlight. */
export function highlightParts(text: string, query: string): { before: string; match: string; after: string } {
  const q = query.trim();
  if (!q) return { before: text, match: '', after: '' };
  const at = text.toLowerCase().indexOf(q.toLowerCase());
  if (at < 0) return { before: text, match: '', after: '' };
  return { before: text.slice(0, at), match: text.slice(at, at + q.length), after: text.slice(at + q.length) };
}

// ---------------------------------------------------------------------------
// Recall
// ---------------------------------------------------------------------------

/** Recall scope chips; ids are the bridge's `scopes` values ('' = every local scope). */
export const RECALL_SCOPES: readonly { id: string; label: string }[] = [
  { id: '', label: 'All' },
  { id: 'task', label: 'Tasks' },
  { id: 'comment', label: 'Comments' },
  { id: 'memory', label: 'Memory' },
  { id: 'message', label: 'Messages' },
  { id: 'topic', label: 'Topics' },
];

export function recallKindLabel(kind: string): string {
  switch (kind) {
    case 'task-chain': return 'Chain';
    case 'task': return 'Task';
    case 'handoff': return 'Handoff';
    case 'decision': return 'Decision';
    case 'dead_end': return 'Dead end';
    case 'hiccup': return 'Hiccup';
    case 'comment': return 'Comment';
    case 'memory': return 'Memory';
    case 'message': return 'Message';
    case 'topic-section': return 'Topic';
    default: return kind ? kind.replace(/[-_]/g, ' ') : 'Item';
  }
}

export function recallKindIcon(kind: string): IconName {
  switch (kind) {
    case 'message':
    case 'comment': return 'chat';
    case 'memory': return 'spark';
    case 'topic-section': return 'layers';
    case 'task-chain':
    case 'task': return 'tasks';
    default: return 'brain';
  }
}

/** Dead ends and hiccups are worth a second look; every other kind is neutral. */
export function recallKindTone(kind: string): 'warning' | 'neutral' {
  return kind === 'dead_end' || kind === 'hiccup' ? 'warning' : 'neutral';
}

/**
 * Where a recalled item opens. A message needs its conversation's agent
 * instance, which the caller resolves (`messageRoute`); it returns '' when it
 * cannot, and the row then stays inert.
 */
export function recallItemRoute(item: PaletteRecallItem, messageRoute: (conversationId: string, messageId: string) => string): string {
  const s = item.source;
  const enc = encodeURIComponent;
  switch (s.kind) {
    case 'message': return s.conversation_id ? messageRoute(s.conversation_id, s.id) : '';
    case 'memory': return `/memory/${enc(s.id)}`;
    case 'topic-section': return s.project_id ? `/projects/${enc(s.project_id)}/knowledge` : '/knowledge';
    case 'task-chain': return s.chain_id || s.id ? `/chains/${enc(s.chain_id || s.id)}` : '';
    default:
      if (s.chain_id && s.task_id) return `/chains/${enc(s.chain_id)}/tasks/${enc(s.task_id)}`;
      return s.chain_id ? `/chains/${enc(s.chain_id)}` : '';
  }
}

/**
 * The bridge's lexical excerpt marks matches with `[` `]` (an FTS5 snippet).
 * Strip those markers rather than show them; the query is highlighted instead.
 */
export function cleanRecallExcerpt(excerpt: string): string {
  return excerpt.replace(/\[([^\[\]]*)\]/g, '$1').replace(/\s+/g, ' ').trim();
}

export function recallModeLabel(mode: string): string {
  return mode === 'hybrid' ? 'Hybrid' : 'Lexical';
}

/** Plain words for the bundle's warnings; unknown codes are not shown. */
export function recallWarningText(warnings: readonly string[]): string {
  const words: string[] = [];
  for (const code of warnings) {
    switch (code) {
      case 'index_warming': words.push('Recall index is still building'); break;
      case 'index_stale': words.push('Recall index may be out of date'); break;
      case 'vault_locked': words.push('Vault is locked on this bridge'); break;
      case 'index_unavailable': words.push('Recall index is unavailable'); break;
      default: break;
    }
  }
  return words.join(' · ');
}

/**
 * Why recall could not run, from a relay or bridge-selection error code
 * (selectSearchBridges, REQ-SR-5). Each state has its own words: the palette once
 * said "No unlocked bridge is online" for a bridge that was online and unlocked
 * but whose chain-title index was not built, so the offline text is reserved for a
 * bridge that is not connected.
 */
export function recallErrorMessage(code: string): string {
  switch (code) {
    case 'bridge_offline': return 'No bridge is online, so recall can\'t run.';
    case 'bridge_vault_locked': return 'Your bridge is online, but its vault is locked. Unlock it to recall.';
    case 'bridge_waking_timeout': return 'Your cloud bridge is still waking up. Try again in a moment.';
    // Holds on the cloud bridge (fixed copy, never the hub's text).
    case 'cloud_bridge_stopped': return 'Your cloud bridge is stopped. Start it in Settings › Cloud bridge to recall.';
    case 'cloud_bridge_limit_reached': return "You have used this month's cloud bridge hours, so recall can't wake it.";
    case 'cloud_bridge_paused': return "Cloud bridges are paused on this hub, so recall can't wake yours.";
    case 'cloud_bridge_plan_required': return "The cloud bridge is part of the Hobbyist plan, so recall can't wake it. Upgrade in Settings › Account.";
    case 'vault_locked': return 'Your vault is locked. Recall reads the index on your bridge, which opens only while the vault is unlocked.';
    case 'search_key_unavailable': return 'The search key is not ready on this device yet. Try again shortly.';
    case 'search_not_ready': return 'The recall index on your bridge is still building. Try again shortly.';
    case 'search_index_error': return 'The search index on your bridge failed to build; see the bridge\'s log.';
    case 'deadline_exceeded':
    case 'bridge_timeout': return 'Recall timed out.';
    case 'query_too_short': return `Type at least ${RECALL_MIN_CHARS} characters to recall.`;
    default: return 'Recall is unavailable right now.';
  }
}

export function relativeTime(value: string, now = Date.now()): string {
  const t = new Date(value || '').getTime();
  if (!Number.isFinite(t) || t <= 0) return '';
  const min = Math.floor((now - t) / 60000);
  if (min < 1) return 'just now';
  if (min < 60) return `${min}m ago`;
  const h = Math.floor(min / 60);
  if (h < 24) return `${h}h ago`;
  const d = Math.floor(h / 24);
  if (d < 30) return `${d}d ago`;
  return new Date(t).toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
}

// ---------------------------------------------------------------------------
// Recall scheduling
// ---------------------------------------------------------------------------

export type RecallOutcome<T> = { ok: true; value: T; error?: undefined } | { ok: false; error: string; value?: undefined };

export type RecallSchedulerOptions<T> = {
  /**
   * Runs one recall. The signal aborts it when the query is superseded or nobody is
   * waiting any more; recallEncrypted then tells the bridge to skip it if queued.
   */
  run: (key: string, signal: AbortSignal) => Promise<T>;
  debounceMs?: number;
  ttlMs?: number;
  cacheSize?: number;
  now?: () => number;
  setTimer?: (fn: () => void, ms: number) => unknown;
  clearTimer?: (handle: unknown) => void;
};

/**
 * Keeps type-ahead recall cheap for the bridge:
 *  - debounce: a query starts only after the typist pauses;
 *  - one at a time: when a new query is due, the running one is aborted (and the
 *    bridge told to skip it if it is still queued) before the new one starts;
 *  - stop asking: an empty key (left the Recall tab, cleared the query) or cancel()
 *    (palette closed) aborts the running recall at once;
 *  - cache: successful answers are reused for `ttlMs`, so backspacing, retyping,
 *    switching tabs or reopening the palette does not ask again;
 *  - a running recall for the key wanted again is kept, not restarted.
 * Errors and aborted runs are not cached.
 */
export function createRecallScheduler<T>(options: RecallSchedulerOptions<T>) {
  const debounceMs = options.debounceMs ?? RECALL_DEBOUNCE_MS;
  const ttlMs = options.ttlMs ?? RECALL_CACHE_TTL_MS;
  const cacheSize = options.cacheSize ?? RECALL_CACHE_SIZE;
  const now = options.now ?? (() => Date.now());
  const setTimer = options.setTimer ?? ((fn, ms) => setTimeout(fn, ms));
  const clearTimer = options.clearTimer ?? ((h) => clearTimeout(h as ReturnType<typeof setTimeout>));
  const cache = new Map<string, { at: number; value: T }>();
  let wanted = '';
  let listener: ((key: string, outcome: RecallOutcome<T>) => void) | null = null;
  let timer: unknown = null;
  let running: { key: string; controller: AbortController } | null = null;

  const cached = (key: string): T | undefined => {
    const hit = cache.get(key);
    if (!hit) return undefined;
    if (now() - hit.at > ttlMs) { cache.delete(key); return undefined; }
    cache.delete(key); cache.set(key, hit); // refresh LRU order
    return hit.value;
  };
  const remember = (key: string, value: T) => {
    cache.delete(key);
    cache.set(key, { at: now(), value });
    while (cache.size > cacheSize) cache.delete(cache.keys().next().value as string);
  };
  const stopTimer = () => { if (timer !== null) { clearTimer(timer); timer = null; } };
  const abortRunning = () => { if (running) { running.controller.abort(); running = null; } };

  const start = (key: string) => {
    abortRunning();
    const controller = new AbortController();
    const self = { key, controller };
    running = self;
    options.run(key, controller.signal).then(
      (value) => {
        if (controller.signal.aborted) return;
        remember(key, value);
        if (running === self) running = null;
        if (key === wanted) listener?.(key, { ok: true, value });
      },
      (error: any) => {
        if (controller.signal.aborted) return;
        if (running === self) running = null;
        if (key === wanted) listener?.(key, { ok: false, error: String(error?.code || 'unavailable') });
      },
    );
  };

  return {
    /**
     * Ask for `key` ('' stops asking and aborts the running recall). Returns the
     * cached answer at once when there is one; otherwise the listener gets the
     * outcome later.
     */
    request(key: string, onOutcome: (key: string, outcome: RecallOutcome<T>) => void): T | undefined {
      wanted = key;
      listener = onOutcome;
      stopTimer();
      if (!key) { abortRunning(); return undefined; }
      const hit = cached(key);
      if (hit !== undefined) { if (running && running.key !== key) abortRunning(); return hit; }
      if (running?.key === key) return undefined;
      timer = setTimer(() => { timer = null; if (key === wanted) start(key); }, debounceMs);
      return undefined;
    },
    /** The palette closed: drop the pending query and abort the running one. */
    cancel() {
      wanted = '';
      listener = null;
      stopTimer();
      abortRunning();
    },
    /** For tests and diagnostics. */
    get inFlight() { return running?.key ?? ''; },
  };
}
