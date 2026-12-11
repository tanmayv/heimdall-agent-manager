// Pure helpers for repo-task delivery views: labels, tones, the one-line
// sentence, counts, progress steps and chain grouping. No React, no fetches,
// so tests/ui_delivery_model_test.ts can pin every rule.

import type { Tone } from '../ui/types';
import type { ChainPr, DeliveryRow, DeliveryState, Repo, ShownState, TaskRepoInfo } from '../../api/endpoints/delivery';

export const STATE_META: Record<ShownState, { label: string; tone: Tone }> = {
  in_pr: { label: 'In PR', tone: 'pending' },
  working: { label: 'Working', tone: 'neutral' },
  no_changes: { label: 'No changes', tone: 'neutral' },
  uncommitted: { label: 'Uncommitted', tone: 'warning' },
  not_pushed: { label: 'Not pushed', tone: 'warning' },
  pushed: { label: 'Pushed', tone: 'info' },
  landed: { label: 'Landed', tone: 'success' },
  attention: { label: 'Needs attention', tone: 'danger' },
};

export function stateMeta(state: string | undefined): { label: string; tone: Tone } {
  return STATE_META[(state || '') as ShownState] ?? { label: 'Unknown', tone: 'neutral' };
}

/** The state a row shows (older hubs send no shown_state). */
export function shownState(row: Pick<DeliveryRow, 'state'> & { shown_state?: ShownState } | null | undefined): ShownState {
  return (row?.shown_state || row?.state || 'working') as ShownState;
}

/** "In PR #142", "Landed via #139", else the state's label. */
export function shownLabel(row: DeliveryRow): string {
  const shown = shownState(row);
  if (shown === 'in_pr' && row.pr) return row.pr.number ? `In PR #${row.pr.number}` : 'In PR';
  if (shown === 'landed' && row.landed_via === 'pr' && row.pr?.number) return `Landed via #${row.pr.number}`;
  return stateMeta(shown).label;
}

/** The PR's short name: "#142", or its title / "PR" when the link has no number. */
export function prName(pr: { number: number; title?: string }): string {
  return pr.number ? `#${pr.number}` : (pr.title || 'PR');
}

/** Open PRs first, then merged, then closed; newest first within each. */
export function sortPrs(prs: ChainPr[]): ChainPr[] {
  const rank = (s: string) => (s === 'open' || s === 'draft' ? 0 : s === 'merged' ? 1 : 2);
  return [...prs].sort((a, b) => rank(a.state) - rank(b.state) || b.created_at - a.created_at);
}

export const PR_STATE_LABEL: Record<string, string> = { open: 'Open', draft: 'Draft', merged: 'Merged', closed: 'Closed' };

/** The PR link a pasted value names: an http(s) URL, trimmed; '' otherwise. */
export function prLinkFrom(value: string): string {
  const v = value.trim();
  return /^https?:\/\/\S+$/i.test(v) ? v : '';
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
    case 'not_pushed':
      if (row.shown_state === 'in_pr' && row.pr) return `In PR ${prName(row.pr)}, but ${plural(row.commits, 'commit')} are only on the task's machine.`;
      return `${plural(row.commits, 'commit')} only on this machine. Not pushed yet.`;
    case 'pushed':
      if (row.shown_state === 'in_pr' && row.pr) return `In PR ${prName(row.pr)}${row.pr.state === 'draft' ? ' (draft)' : ''}. Lands when it merges into ${dest}.`;
      return `Pushed to origin. Not in ${dest} yet.`;
    case 'landed': {
      if (row.source === 'migrated') {
        return repo?.remote_url
          ? `In ${dest}, as the old tracker saw it. Re-check to confirm it is on origin.`
          : `In ${dest}, as the old tracker saw it. Re-check to confirm it is in ${dest}.`;
      }
      const via = row.landed_via === 'pr' && row.pr ? ` via PR ${prName(row.pr)}` : '';
      return row.landed_sha ? `In ${dest} as ${row.landed_sha.slice(0, 7)}${via}.` : `In ${dest}${via}.`;
    }
    case 'attention':
      if (row.shown_state === 'in_pr' && row.pr) return `In PR ${prName(row.pr)}. Lands when it merges into ${dest}.`;
      return row.note || 'Needs attention before it can land.';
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
    case 'migrated': return 'carried over from the old tracker';
    case 'forge': return 'from GitHub';
    case '': return '';
    default: return `from ${source}`;
  }
}

// Order of the bar segments and the legend: worst news last, so it is never
// hidden at the end of a long bar.
const SEGMENT_ORDER: ShownState[] = ['landed', 'in_pr', 'pushed', 'not_pushed', 'uncommitted', 'working', 'no_changes', 'attention'];

export type DeliveryGroup = {
  key: string;
  repoId: string;
  repoName: string;
  remoteUrl: string;
  dest: string;
  segments: Array<{ state: ShownState; count: number }>;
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
    const counts = new Map<ShownState, number>();
    for (const t of g.tasks) counts.set(shownState(t), (counts.get(shownState(t)) ?? 0) + 1);
    g.segments = SEGMENT_ORDER.filter((s) => counts.has(s)).map((state) => ({ state, count: counts.get(state)! }));
  }
  return [...groups.values()].sort((a, b) => a.repoName.localeCompare(b.repoName) || a.dest.localeCompare(b.dest));
}

/** The collapsed row's summary: the worst news first, else how much landed. */
export function chainSummary(rows: DeliveryRow[]): { text: string; tone: Tone } {
  const count = (s: ShownState) => rows.filter((r) => shownState(r) === s).length;
  const attention = count('attention');
  if (attention) return { text: attention === 1 ? '1 needs attention' : `${attention} need attention`, tone: 'danger' };
  const unpushed = count('not_pushed') + count('uncommitted');
  if (unpushed) return { text: `${unpushed} not pushed`, tone: 'warning' };
  const tracked = rows.filter((r) => r.state !== 'no_changes' && r.state !== 'working').length;
  if (!tracked) return { text: rows.length ? 'Nothing submitted' : 'No repo tasks', tone: 'neutral' };
  const inPr = count('in_pr');
  const landed = `${count('landed')}/${tracked} landed`;
  return { text: inPr ? `${inPr} in PR · ${landed}` : landed, tone: count('landed') === tracked ? 'success' : 'neutral' };
}

/** The home widget's line: what needs a person first, then PRs waiting, then landed. '' without repo tasks. */
export function chainDeliveryLine(rows: DeliveryRow[]): { text: string; tone: Tone } {
  const counts = new Map<string, number>();
  for (const r of rows) counts.set(shownState(r), (counts.get(shownState(r)) ?? 0) + 1);
  return deliveryLineFromCounts([...counts].map(([state, tasks]) => ({ state, tasks })));
}

/** The same line from per-state counts (the chain list's delivery_counts). */
export function deliveryLineFromCounts(counts: Array<{ state: string; tasks: number }> | undefined): { text: string; tone: Tone } {
  const count = (s: string) => (counts ?? []).filter((c) => c.state === s).reduce((n, c) => n + c.tasks, 0);
  const tracked = (counts ?? []).filter((c) => c.state !== 'no_changes' && c.state !== 'working').reduce((n, c) => n + c.tasks, 0);
  if (!tracked) return { text: '', tone: 'neutral' };
  const landed = count('landed');
  const parts: string[] = [];
  const attention = count('attention');
  if (attention) parts.push(attention === 1 ? '1 needs attention' : `${attention} need attention`);
  const inPr = count('in_pr');
  if (inPr) parts.push(`${inPr} in PR`);
  parts.push(landed === tracked ? `All ${landed} landed` : `${landed} of ${tracked} landed`);
  return { text: parts.join(' · '), tone: attention ? 'danger' : landed === tracked ? 'success' : inPr ? 'pending' : 'neutral' };
}

/** Board filter: which delivery chips a row matches. */
export type DeliveryFilterKey = 'not_landed' | 'attention' | 'in_pr' | 'landed';
export const DELIVERY_FILTERS: Array<{ key: DeliveryFilterKey; label: string }> = [
  { key: 'not_landed', label: 'Not landed' },
  { key: 'attention', label: 'Needs attention' },
  { key: 'in_pr', label: 'In a PR' },
  { key: 'landed', label: 'Landed' },
];
export function rowMatchesFilter(row: DeliveryRow | undefined, key: DeliveryFilterKey): boolean {
  if (!row) return false;
  const s = shownState(row);
  switch (key) {
    case 'not_landed': return s !== 'landed' && s !== 'no_changes';
    case 'attention': return s === 'attention';
    case 'in_pr': return s === 'in_pr';
    case 'landed': return s === 'landed';
  }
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

/** A hint for a typed destination branch: '' when it looks like a branch name. */
export function deliveryRefHint(ref: string): string {
  const r = ref.trim().replace(/^refs\/heads\//, '');
  if (!r) return "The repo's default branch";
  if (/\s|\.\.|[~^:?*[\\]|^[-/]|\/$|\.lock$|@\{/.test(r)) return 'Not a valid branch name';
  return 'A branch that does not exist yet is created by the first merge';
}

/**
 * Why approving will not land the task: its PR was closed without merging, so
 * the hub holds the merge until Retry merge (or the PR is reopened). Null when
 * nothing is held.
 */
export function closedPrWarning(row: Pick<DeliveryRow, 'state' | 'pr'> | null | undefined): string | null {
  if (!row?.pr || row.pr.state !== 'closed' || row.state === 'landed' || row.state === 'no_changes') return null;
  const name = row.pr.number ? `PR #${row.pr.number}` : 'Its PR';
  return `${name} was closed without merging, so approving will not land this work. Use Retry merge in the task's Delivery section to merge it with the hub, or reopen the PR.`;
}
