// Pure model for the recall views (REQ-CITE-5). Rows come from the bridges
// that hold them (fetchRecallCitationsEncrypted); this module only merges and
// groups them, so it is testable without React or RTK.
import type { RecallCitationRow } from './taskChainSearch';

export type RecallRow = RecallCitationRow & { bridge_id: string };

/** Cached state for one task or conversation: rows so far and a cursor per bridge. */
export type RecallCache = {
  rows: RecallRow[];
  cursors: Record<string, number>;
  /** Bridges whose last read failed, with the error code. Cleared on a later success. */
  unavailable: Record<string, string>;
  /** False when any bridge returned rows without titles (its vault was locked). */
  titlesAvailable: boolean;
  /** Set on a fetched page that re-read every bridge from the start. */
  fullRead?: boolean;
};

export const EMPTY_RECALL: RecallCache = { rows: [], cursors: {}, unavailable: {}, titlesAvailable: true };

export const recallRowKey = (row: Pick<RecallRow, 'bridge_id' | 'seq'>) => `${row.bridge_id}:${row.seq}`;

/**
 * Merge a fetched page into the cache. Rows are keyed by bridge and seq, so a
 * re-read (for example to pick up titles after an unlock) replaces rather than
 * duplicates. Cursors only move forward.
 */
export function mergeRecall(current: RecallCache | undefined, page: RecallCache): RecallCache {
  const base = current ?? EMPTY_RECALL;
  const byKey = new Map(base.rows.map((row) => [recallRowKey(row), row]));
  for (const row of page.rows) {
    const prior = byKey.get(recallRowKey(row));
    // A locked re-read keeps what an unlocked read already showed.
    byKey.set(recallRowKey(row), prior && !row.title && prior.title
      ? { ...row, title: prior.title, item_conversation_id: row.item_conversation_id || prior.item_conversation_id }
      : row);
  }
  const cursors = { ...base.cursors };
  for (const [bridge, after] of Object.entries(page.cursors)) cursors[bridge] = Math.max(cursors[bridge] ?? 0, after);
  const unavailable = { ...base.unavailable };
  for (const bridge of Object.keys(page.cursors)) if (!(bridge in page.unavailable)) delete unavailable[bridge];
  Object.assign(unavailable, page.unavailable);
  const rows = [...byKey.values()].sort((a, b) => a.at_ms - b.at_ms || a.seq - b.seq);
  // An empty incremental page from an unlocked bridge says nothing about older
  // untitled rows; only a full re-read can clear the flag.
  const titlesAvailable = page.titlesAvailable && (base.titlesAvailable || Boolean(page.fullRead));
  return { rows, cursors, unavailable, titlesAvailable };
}

/** True when cached rows lack titles that an unlocked bridge could now supply. */
export function recallNeedsTitles(cache: RecallCache | undefined): boolean {
  return Boolean(cache && !cache.titlesAvailable && cache.rows.some((row) => !row.title));
}

export type RecallItem = {
  itemId: string;
  /** A message's title is a preview of its body. */
  title: string;
  /** For a message, the conversation that holds it, so the row can open it there. */
  conversationId: string;
  cited: boolean;
  selfFound: boolean;
  atMs: number;
};

export type RecallSubject = {
  subjectId: string;
  surface: 'message' | 'task';
  /** Items recall offered, in the order they were shown; `cited` marks the ones the agent named. */
  shown: RecallItem[];
  /** Items the agent named that recall never showed it (found on its own). */
  selfFound: RecallItem[];
  citedCount: number;
};

/** A cited id counts for a shown item when it names the item itself, its base id or one of its parts. */
export function recallIdsMatch(shown: string, cited: string): boolean {
  return shown === cited || shown.startsWith(`${cited}:`) || cited.startsWith(`${shown}:`);
}

/** Group rows by subject (a message id or a task id). */
export function groupRecall(rows: RecallRow[]): Map<string, RecallSubject> {
  const subjects = new Map<string, RecallSubject>();
  const subject = (row: RecallRow) => {
    let entry = subjects.get(row.subject_id);
    if (!entry) {
      entry = { subjectId: row.subject_id, surface: row.surface, shown: [], selfFound: [], citedCount: 0 };
      subjects.set(row.subject_id, entry);
    }
    return entry;
  };
  const ordered = [...rows].sort((a, b) => a.at_ms - b.at_ms || a.seq - b.seq);
  for (const row of ordered) {
    if (row.kind !== 'shown') continue;
    const entry = subject(row);
    if (!entry.shown.some((item) => item.itemId === row.item_id)) {
      entry.shown.push({ itemId: row.item_id, title: row.title, conversationId: row.item_conversation_id ?? '', cited: false, selfFound: false, atMs: row.at_ms });
    }
  }
  for (const row of ordered) {
    if (row.kind !== 'cited') continue;
    const entry = subject(row);
    const hit = row.self_found ? undefined : entry.shown.find((item) => recallIdsMatch(item.itemId, row.item_id));
    if (hit) {
      hit.cited = true;
      if (!hit.title && row.title) hit.title = row.title;
      if (!hit.conversationId && row.item_conversation_id) hit.conversationId = row.item_conversation_id;
    } else if (!entry.selfFound.some((item) => item.itemId === row.item_id)) {
      entry.selfFound.push({ itemId: row.item_id, title: row.title, conversationId: row.item_conversation_id ?? '', cited: true, selfFound: true, atMs: row.at_ms });
    }
  }
  for (const entry of subjects.values()) entry.citedCount = entry.shown.filter((item) => item.cited).length;
  return subjects;
}

/** "2 of 5 cited": the agent named 2 of the 5 items recall showed. Unnamed use is not counted. */
export function recallCitedLabel(subject: Pick<RecallSubject, 'shown' | 'citedCount'>): string {
  return `${subject.citedCount} of ${subject.shown.length} cited`;
}

/** Human label for an item kind, from its id prefix. */
export function recallItemKind(itemId: string): string {
  if (itemId.startsWith('task_')) return itemId.includes(':') ? 'Task decision' : 'Task';
  if (itemId.startsWith('mem_')) return 'Memory';
  if (itemId.startsWith('ktop_')) return 'Topic';
  if (itemId.startsWith('msg_')) return 'Message';
  return 'Item';
}

/** True for a recalled chat message, which the row previews and can open. */
export function recallItemIsMessage(itemId: string): boolean {
  return itemId.startsWith('msg_');
}

export function recallUnavailableMessage(code: string): string {
  switch (code) {
    case 'vault_locked': return 'Unlock your vault to see recall data.';
    case 'search_key_unavailable': return 'Recall data is not ready on this device yet.';
    case 'bridge_offline': return 'Recall data unavailable: the bridge that holds it is offline.';
    case 'deadline_exceeded':
    case 'bridge_timeout': return 'Recall data unavailable: the bridge did not answer in time.';
    default: return 'Recall data unavailable right now.';
  }
}
