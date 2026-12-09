// Pure helpers for repo-task delivery views: labels, tones, the one-line
// sentence, counts, progress steps and chain grouping. No React, no fetches,
// so tests/ui_delivery_model_test.ts can pin every rule.

import type { Tone } from '../ui/types';
import type { DeliveryRow, DeliveryState, Repo, TaskRepoInfo } from '../../api/endpoints/delivery';

export const STATE_META: Record<DeliveryState, { label: string; tone: Tone }> = {
  working: { label: 'Working', tone: 'neutral' },
  no_changes: { label: 'No changes', tone: 'neutral' },
  uncommitted: { label: 'Uncommitted', tone: 'warning' },
  not_pushed: { label: 'Not pushed', tone: 'warning' },
  pushed: { label: 'Pushed', tone: 'info' },
  landed: { label: 'Landed', tone: 'success' },
  attention: { label: 'Needs attention', tone: 'danger' },
};

export function stateMeta(state: string | undefined): { label: string; tone: Tone } {
  return STATE_META[(state || '') as DeliveryState] ?? { label: 'Unknown', tone: 'neutral' };
}

const plural = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;

/** "3 commits · 6 files" (or "No code changes"). */
export function countsText(row: Pick<DeliveryRow, 'commits' | 'files'>): string {
  if (!row.commits && !row.files) return 'No code changes';
  return `${plural(row.commits, 'commit')} · ${plural(row.files, 'file')}`;
}

/** The one sentence under the state: what it means, in the user's words. */
export function deliverySentence(row: DeliveryRow | null, repo: TaskRepoInfo | null): string {
  const dest = row?.dest_ref || repo?.dest || 'the destination';
  if (!repo) return 'No repo. Delivery tracking is off, and the agent works in the project folder.';
  if (!row) return 'Not started. The worktree is created when the task is picked up.';
  if (row.worktree === 'failed') return row.note ? `The worktree could not be prepared: ${row.note}` : 'The worktree could not be prepared.';
  if (row.worktree === 'preparing') return row.note ? `Preparing the worktree: ${row.note}.` : 'Preparing the worktree.';
  switch (row.state) {
    case 'working': return 'Work in progress. Nothing submitted yet.';
    case 'no_changes': return 'Submitted with no code changes.';
    case 'uncommitted': return 'Submitted with changes that were never committed.';
    case 'not_pushed': return `${plural(row.commits, 'commit')} only on this machine. Not pushed yet.`;
    case 'pushed': return `Pushed to origin. Not in ${dest} yet.`;
    case 'landed': return row.landed_sha ? `In ${dest} as ${row.landed_sha.slice(0, 7)}.` : `In ${dest}.`;
    case 'attention': return row.note || 'Needs attention before it can land.';
  }
  return '';
}

/** Committed, pushed, landed: how far the work has got. */
export function progressSteps(row: DeliveryRow | null): Array<{ key: 'committed' | 'pushed' | 'landed'; label: string; done: boolean }> {
  const s = row?.state;
  const landed = s === 'landed';
  const pushed = landed || s === 'pushed';
  const committed = pushed || s === 'not_pushed' || (row?.commits ?? 0) > 0;
  return [
    { key: 'committed', label: 'Committed', done: committed },
    { key: 'pushed', label: 'Pushed', done: pushed },
    { key: 'landed', label: 'Landed', done: landed },
  ];
}

/** "just now", "5m ago", "3h ago", "2d ago"; "" for 0. */
export function relativeAge(ms: number, now = Date.now()): string {
  if (!ms) return '';
  const minutes = Math.max(0, Math.floor((now - ms) / 60000));
  if (minutes < 1) return 'just now';
  if (minutes < 60) return `${minutes}m ago`;
  if (minutes < 1440) return `${Math.floor(minutes / 60)}h ago`;
  return `${Math.floor(minutes / 1440)}d ago`;
}

/** Where a fact came from, for the as-of caption. */
export function sourceLabel(source: string): string {
  switch (source) {
    case 'submit': return 'from submit';
    case 'merge': return 'from merge';
    case 'forge': return 'from GitHub';
    case '': return '';
    default: return `from ${source}`;
  }
}

// Order of the bar segments and the legend: worst news last, so it is never
// hidden at the end of a long bar.
const SEGMENT_ORDER: DeliveryState[] = ['landed', 'pushed', 'not_pushed', 'uncommitted', 'working', 'no_changes', 'attention'];

export type DeliveryGroup = {
  key: string;
  repoId: string;
  repoName: string;
  remoteUrl: string;
  dest: string;
  segments: Array<{ state: DeliveryState; count: number }>;
  totals: { commits: number; files: number; adds: number; dels: number };
  tasks: DeliveryRow[];
};

/** Rows grouped by repo and destination, groups by repo name then destination. */
export function groupChainRows(rows: DeliveryRow[], repos: Repo[] = []): DeliveryGroup[] {
  const names = new Map(repos.map((r) => [r.repo_id, r] as const));
  const groups = new Map<string, DeliveryGroup>();
  for (const row of rows) {
    const key = `${row.repo_id}\u0000${row.dest_ref}`;
    let g = groups.get(key);
    if (!g) {
      const repo = names.get(row.repo_id);
      g = { key, repoId: row.repo_id, repoName: repo?.name || row.repo_id, remoteUrl: repo?.remote_url || '', dest: row.dest_ref,
        segments: [], totals: { commits: 0, files: 0, adds: 0, dels: 0 }, tasks: [] };
      groups.set(key, g);
    }
    g.tasks.push(row);
    g.totals.commits += row.commits || 0;
    g.totals.files += row.files || 0;
    g.totals.adds += row.adds || 0;
    g.totals.dels += row.dels || 0;
  }
  for (const g of groups.values()) {
    const counts = new Map<DeliveryState, number>();
    for (const t of g.tasks) counts.set(t.state, (counts.get(t.state) ?? 0) + 1);
    g.segments = SEGMENT_ORDER.filter((s) => counts.has(s)).map((state) => ({ state, count: counts.get(state)! }));
  }
  return [...groups.values()].sort((a, b) => a.repoName.localeCompare(b.repoName) || a.dest.localeCompare(b.dest));
}

/** The collapsed row's summary: the worst news first, else how much landed. */
export function chainSummary(rows: DeliveryRow[]): { text: string; tone: Tone } {
  const count = (s: DeliveryState) => rows.filter((r) => r.state === s).length;
  const attention = count('attention');
  if (attention) return { text: attention === 1 ? '1 needs attention' : `${attention} need attention`, tone: 'danger' };
  const unpushed = count('not_pushed') + count('uncommitted');
  if (unpushed) return { text: `${unpushed} not pushed`, tone: 'warning' };
  const tracked = rows.filter((r) => r.state !== 'no_changes' && r.state !== 'working').length;
  if (!tracked) return { text: rows.length ? 'Nothing submitted' : 'No repo tasks', tone: 'neutral' };
  return { text: `${count('landed')}/${tracked} landed`, tone: count('landed') === tracked ? 'success' : 'neutral' };
}

/** Rows keyed by task, for the board's cards. */
export function rowsByTask(rows: DeliveryRow[] | undefined): Map<string, DeliveryRow> {
  return new Map((rows ?? []).map((r) => [r.task_id, r] as const));
}

/** Short machine label: a bridge id is long; its tail is enough beside the path. */
export function machineLabel(bridgeId: string): string {
  if (!bridgeId) return 'unknown machine';
  return bridgeId.length > 14 ? `…${bridgeId.slice(-8)}` : bridgeId;
}

/** The first seven characters of a commit SHA. */
export function shortSha(sha: string): string {
  return (sha || '').slice(0, 7);
}

/** How a unified-diff line is shown. */
export function diffLineKind(line: string): 'add' | 'del' | 'hunk' | 'meta' | 'context' {
  if (line.startsWith('+++') || line.startsWith('---') || line.startsWith('diff ') || line.startsWith('index ') || line.startsWith('new file') || line.startsWith('deleted file') || line.startsWith('Binary')) return 'meta';
  if (line.startsWith('@@')) return 'hunk';
  if (line.startsWith('+')) return 'add';
  if (line.startsWith('-')) return 'del';
  return 'context';
}
