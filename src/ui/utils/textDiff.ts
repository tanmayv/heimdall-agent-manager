/**
 * Line diff for comparing two artifact versions (REQ-ART-U2). The Hub is vault-blind,
 * so the comparison runs here on the decrypted text.
 *
 * Myers' O((N+M)·D) algorithm after trimming the common prefix and suffix, so a small
 * edit in a large document stays cheap. The edit distance is bounded: two texts more
 * than MAX_EDITS lines apart are reported `tooLarge` instead of locking the tab.
 * Pure (no React / DOM).
 */

export type DiffLineKind = 'context' | 'add' | 'remove';

export type DiffLine = {
  kind: DiffLineKind;
  text: string;
  /** 1-based line in the old text (absent for an added line). */
  oldNo?: number;
  /** 1-based line in the new text (absent for a removed line). */
  newNo?: number;
};

export type DiffHunk = {
  /** Unchanged lines hidden before this hunk (collapsed context). */
  skippedBefore: number;
  lines: DiffLine[];
};

export type TextDiff = {
  hunks: DiffHunk[];
  /** Unchanged lines hidden after the last hunk. */
  skippedAfter: number;
  added: number;
  removed: number;
  identical: boolean;
  /** Over DIFF_MAX_LINES lines, or more than DIFF_MAX_EDITS lines apart; no hunks were computed. */
  tooLarge: boolean;
};

/** Worst case the trace holds ~DIFF_MAX_EDITS² Int32s (≈9 MB), freed once the diff returns. */
export const DIFF_MAX_EDITS = 1500;
export const DIFF_CONTEXT_LINES = 3;
/** Versions longer than this (per side) are not compared in the browser. */
export const DIFF_MAX_LINES = 50_000;

/** Splits text into lines; CRLF and CR are line breaks too, and a final newline adds no empty line. */
export function splitLines(text: string): string[] {
  if (!text) return [];
  const lines = text.replace(/\r\n?/g, '\n').split('\n');
  if (lines.length > 1 && lines[lines.length - 1] === '') lines.pop();
  return lines;
}

/** The edit script between a and b as context/add/remove lines, or null past maxEdits. */
export function diffLines(a: string[], b: string[], maxEdits = DIFF_MAX_EDITS): DiffLine[] | null {
  let start = 0;
  while (start < a.length && start < b.length && a[start] === b[start]) start++;
  let endA = a.length;
  let endB = b.length;
  while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) { endA--; endB--; }

  const middle = myers(a.slice(start, endA), b.slice(start, endB), maxEdits);
  if (!middle) return null;

  const out: DiffLine[] = [];
  for (let i = 0; i < start; i++) out.push({ kind: 'context', text: a[i], oldNo: i + 1, newNo: i + 1 });
  let oldNo = start;
  let newNo = start;
  for (const op of middle) {
    if (op.kind === 'context') out.push({ kind: 'context', text: op.text, oldNo: ++oldNo, newNo: ++newNo });
    else if (op.kind === 'remove') out.push({ kind: 'remove', text: op.text, oldNo: ++oldNo });
    else out.push({ kind: 'add', text: op.text, newNo: ++newNo });
  }
  for (let i = endA; i < a.length; i++) out.push({ kind: 'context', text: a[i], oldNo: ++oldNo, newNo: ++newNo });
  return out;
}

type Op = { kind: DiffLineKind; text: string };

function myers(a: string[], b: string[], maxEdits: number): Op[] | null {
  const n = a.length;
  const m = b.length;
  if (n === 0) return b.map((text) => ({ kind: 'add' as const, text }));
  if (m === 0) return a.map((text) => ({ kind: 'remove' as const, text }));
  const max = Math.min(n + m, maxEdits);
  const offset = max + 1;
  let v = new Int32Array(2 * max + 3);
  // trace[d] is V as it stood before round d, kept only over the diagonals round d
  // reads (k-1 .. k+1 for |k| <= d), so the trace costs O(D^2), not O(D * max).
  const trace: Int32Array[] = [];
  for (let d = 0; d <= max; d++) {
    trace.push(v.slice(offset - d - 1, offset + d + 2));
    for (let k = -d; k <= d; k += 2) {
      // Reads k±1 (the other parity, last written in round d-1); writes k.
      let x = (k === -d || (k !== d && v[offset + k - 1] < v[offset + k + 1])) ? v[offset + k + 1] : v[offset + k - 1] + 1;
      let y = x - k;
      while (x < n && y < m && a[x] === b[y]) { x++; y++; }
      v[offset + k] = x;
      if (x >= n && y >= m) return backtrack(trace, a, b, d);
    }
  }
  return null;
}

function backtrack(trace: Int32Array[], a: string[], b: string[], dEnd: number): Op[] {
  const ops: Op[] = [];
  let x = a.length;
  let y = b.length;
  for (let d = dEnd; d > 0; d--) {
    const v = trace[d];
    // trace[d][0] is diagonal -d-1.
    const at = (k: number) => v[k + d + 1];
    const k = x - y;
    const down = k === -d || (k !== d && at(k - 1) < at(k + 1));
    const prevK = down ? k + 1 : k - 1;
    const prevX = at(prevK);
    const prevY = prevX - prevK;
    while (x > prevX && y > prevY) { ops.push({ kind: 'context', text: a[x - 1] }); x--; y--; }
    if (down) { ops.push({ kind: 'add', text: b[y - 1] }); y--; }
    else { ops.push({ kind: 'remove', text: a[x - 1] }); x--; }
  }
  while (x > 0 && y > 0) { ops.push({ kind: 'context', text: a[x - 1] }); x--; y--; }
  return ops.reverse();
}

/** Groups a line diff into hunks with `context` unchanged lines around each change. */
export function toHunks(lines: DiffLine[], context = DIFF_CONTEXT_LINES): { hunks: DiffHunk[]; skippedAfter: number } {
  const changed = lines.map((line) => line.kind !== 'context');
  const keep = new Array<boolean>(lines.length).fill(false);
  changed.forEach((isChange, i) => {
    if (!isChange) return;
    for (let j = Math.max(0, i - context); j <= Math.min(lines.length - 1, i + context); j++) keep[j] = true;
  });
  const hunks: DiffHunk[] = [];
  let skipped = 0;
  let current: DiffHunk | null = null;
  lines.forEach((line, i) => {
    if (!keep[i]) {
      skipped++;
      current = null;
      return;
    }
    if (!current) {
      current = { skippedBefore: skipped, lines: [] };
      hunks.push(current);
      skipped = 0;
    }
    current.lines.push(line);
  });
  return { hunks, skippedAfter: skipped };
}

/** Compares two texts line by line, ready to render. */
export function diffTexts(oldText: string, newText: string, context = DIFF_CONTEXT_LINES, maxEdits = DIFF_MAX_EDITS): TextDiff {
  const a = splitLines(oldText);
  const b = splitLines(newText);
  // The diff runs on the UI thread: bound the work, not just the edit count.
  const lines = a.length > DIFF_MAX_LINES || b.length > DIFF_MAX_LINES ? null : diffLines(a, b, maxEdits);
  if (!lines) return { hunks: [], skippedAfter: 0, added: 0, removed: 0, identical: false, tooLarge: true };
  const added = lines.filter((line) => line.kind === 'add').length;
  const removed = lines.filter((line) => line.kind === 'remove').length;
  const { hunks, skippedAfter } = toHunks(lines, context);
  return { hunks, skippedAfter, added, removed, identical: added === 0 && removed === 0, tooLarge: false };
}

/** JSON is compared pretty-printed with sorted keys, so key order and spacing never show as changes. */
export function normalizeJsonForDiff(text: string): string {
  try {
    return JSON.stringify(sortKeys(JSON.parse(text)), null, 2);
  } catch {
    return text;
  }
}

function sortKeys(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(sortKeys);
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.keys(value as Record<string, unknown>).sort().map((key) => [key, sortKeys((value as Record<string, unknown>)[key])]));
  }
  return value;
}
