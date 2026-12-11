// Repo-task delivery rules: labels, sentences, counts, progress and chain grouping.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_delivery_model_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  chainDeliveryLine,
  closedPrWarning,
  prLinkFrom,
  rowMatchesFilter,
  shownLabel,
  shownState,
  chainSummary,
  countsText,
  deliverySentence,
  diffLineKind,
  groupChainRows,
  progressSteps,
  relativeAge,
  rowsByTask,
  shortSha,
  stateMeta,
} from '../src/ui/components/delivery/deliveryModel.ts';
import type { DeliveryRow } from '../src/ui/api/endpoints/delivery.ts';

function row(over: Partial<DeliveryRow> = {}): DeliveryRow {
  return {
    task_id: 't1', chain_id: 'c1', project_id: '', repo_id: 'repo_a', dest_ref: 'main', bridge_id: 'brg_1', attempt: 1,
    worktree: 'ready', worktree_path: '/h/w/t1', branch: 'heimdall/t1', state: 'pushed', base_sha: '', head_sha: 'a'.repeat(40),
    commits: 3, files: 6, adds: 120, dels: 14, landed_sha: '', landed_via: '', landed_at: 0, source: 'submit',
    observed_at: 0, note: '', updated_at: 0, pr: null, shown_state: (over.state as any) || 'pushed', ...over,
  };
}
const repo = { repo_id: 'repo_a', name: 'tanmayv/app', vcs: 'git', remote_url: 'https://github.com/tanmayv/app', clone_url: '', dest: 'main' };

test('every state has a word and a tone; unknown states stay neutral', () => {
  assert.deepEqual(stateMeta('landed'), { label: 'Landed', tone: 'success' });
  assert.deepEqual(stateMeta('not_pushed'), { label: 'Not pushed', tone: 'warning' });
  assert.deepEqual(stateMeta('attention'), { label: 'Needs attention', tone: 'danger' });
  assert.deepEqual(stateMeta('nonsense'), { label: 'Unknown', tone: 'neutral' });
});

test('counts read as words, with one and many', () => {
  assert.equal(countsText(row()), '3 commits · 6 files');
  assert.equal(countsText(row({ commits: 1, files: 1 })), '1 commit · 1 file');
  assert.equal(countsText(row({ commits: 0, files: 0 })), 'No code changes');
});

test('the sentence explains the state in the user\'s words', () => {
  assert.equal(deliverySentence(null, null), 'No repo. Delivery tracking is off, and the agent works in the project folder.');
  assert.equal(deliverySentence(null, repo), 'Not started. The worktree is created when the task is picked up.');
  assert.equal(deliverySentence(row(), repo), 'Pushed to origin. Not in main yet.');
  assert.equal(deliverySentence(row({ state: 'not_pushed', commits: 2 }), repo), '2 commits only on this machine. Not pushed yet.');
  assert.equal(deliverySentence(row({ state: 'landed', landed_sha: 'b'.repeat(40) }), repo), 'In main as bbbbbbb.');
  assert.equal(deliverySentence(row({ state: 'attention', note: 'conflict: app.txt' }), repo), 'conflict: app.txt');
  assert.equal(deliverySentence(row({ worktree: 'failed', note: 'could not clone' }), repo), 'The worktree could not be prepared: could not clone');
  assert.equal(deliverySentence(row({ worktree: 'preparing', note: 'cloning repo' }), repo), 'Preparing the worktree: cloning repo.');
});

test('progress steps follow the state', () => {
  const done = (r: DeliveryRow | null) => progressSteps(r).map((s) => s.done);
  assert.deepEqual(done(null), [false, false, false]);
  assert.deepEqual(done(row({ state: 'not_pushed' })), [true, false, false]);
  assert.deepEqual(done(row({ state: 'pushed' })), [true, true, false]);
  assert.deepEqual(done(row({ state: 'landed' })), [true, true, true]);
  assert.deepEqual(done(row({ state: 'working', commits: 0 })), [false, false, false]);
});

test('ages are short and relative', () => {
  const now = 10 * 86_400_000;
  assert.equal(relativeAge(0, now), '');
  assert.equal(relativeAge(now - 30_000, now), 'just now');
  assert.equal(relativeAge(now - 5 * 60_000, now), '5m ago');
  assert.equal(relativeAge(now - 3 * 3_600_000, now), '3h ago');
  assert.equal(relativeAge(now - 2 * 86_400_000, now), '2d ago');
});

test('the chain summary leads with the worst news, else how much landed', () => {
  assert.deepEqual(chainSummary([]), { text: 'No repo tasks', tone: 'neutral' });
  assert.deepEqual(chainSummary([row({ state: 'landed' }), row({ state: 'pushed' })]), { text: '1/2 landed', tone: 'neutral' });
  assert.deepEqual(chainSummary([row({ state: 'landed' }), row({ state: 'no_changes' })]), { text: '1/1 landed', tone: 'success' });
  assert.deepEqual(chainSummary([row({ state: 'not_pushed' }), row({ state: 'landed' })]), { text: '1 not pushed', tone: 'warning' });
  assert.deepEqual(chainSummary([row({ state: 'attention' }), row({ state: 'attention' }), row({ state: 'not_pushed' })]), { text: '2 need attention', tone: 'danger' });
});

test('chain rows group by repo and destination with totals and ordered segments', () => {
  const groups = groupChainRows([
    row({ task_id: 'a', state: 'landed' }),
    row({ task_id: 'b', state: 'attention', commits: 1, files: 2, adds: 5, dels: 1 }),
    row({ task_id: 'c', repo_id: 'repo_b', dest_ref: 'release', state: 'not_pushed' }),
  ], [{ repo_id: 'repo_a', name: 'tanmayv/app', vcs: 'git', remote_url: 'https://github.com/tanmayv/app', clone_url: '', default_branch: 'main', project_ids: [] }]);
  assert.equal(groups.length, 2);
  const app = groups.find((g) => g.repoId === 'repo_a')!;
  assert.equal(app.repoName, 'tanmayv/app');
  assert.deepEqual(app.segments.map((s) => s.state), ['landed', 'attention']);
  assert.deepEqual(app.totals, { commits: 4, files: 8, adds: 125, dels: 15 });
  const other = groups.find((g) => g.repoId === 'repo_b')!;
  assert.equal(other.repoName, 'repo_b');
  assert.equal(other.dest, 'release');
  assert.equal(rowsByTask(groups.flatMap((g) => g.tasks)).get('c')?.state, 'not_pushed');
});

test('diff lines are classed by their prefix; SHAs shorten to seven', () => {
  assert.deepEqual(['@@ -1 +1 @@', '+++ b/a', '--- a/a', '+new', '-old', ' same', 'diff --git a/a b/a'].map(diffLineKind),
    ['hunk', 'meta', 'meta', 'add', 'del', 'context', 'meta']);
  assert.equal(shortSha('abcdef0123456789'), 'abcdef0');
});

const PR = { pr_id: 'pr_1', number: 142, url: 'https://github.com/tanmayv/app/pull/142', title: 'Retry', state: 'open' as const };

test('a PR names the state: In PR #n while open, Landed via #n once merged', () => {
  const inPr = row({ shown_state: 'in_pr', pr: PR });
  assert.equal(shownState(inPr), 'in_pr');
  assert.equal(shownLabel(inPr), 'In PR #142');
  assert.match(deliverySentence(inPr, repo), /^In PR #142\. Lands when it merges into main\./);
  const landed = row({ state: 'landed', shown_state: 'landed', landed_via: 'pr', landed_sha: 'b'.repeat(40), pr: { ...PR, state: 'merged' } });
  assert.equal(shownLabel(landed), 'Landed via #142');
  assert.equal(deliverySentence(landed, repo), 'In main as bbbbbbb via PR #142.');
  // Older hubs send no shown_state: the stored state is shown.
  assert.equal(shownState({ state: 'pushed' } as any), 'pushed');
});

test('the home line leads with attention, then PRs, then landed', () => {
  assert.deepEqual(chainDeliveryLine([]), { text: '', tone: 'neutral' });
  const rows = [row({ state: 'attention', shown_state: 'attention' }), row({ shown_state: 'in_pr', pr: PR }), row({ state: 'landed', shown_state: 'landed' })];
  assert.deepEqual(chainDeliveryLine(rows), { text: '1 needs attention · 1 in PR · 1 of 3 landed', tone: 'danger' });
  assert.deepEqual(chainDeliveryLine([row({ state: 'landed', shown_state: 'landed' })]), { text: 'All 1 landed', tone: 'success' });
});

test('board filter chips match by shown state', () => {
  assert.equal(rowMatchesFilter(row({ shown_state: 'in_pr', pr: PR }), 'in_pr'), true);
  assert.equal(rowMatchesFilter(row({ shown_state: 'in_pr', pr: PR }), 'not_landed'), true);
  assert.equal(rowMatchesFilter(row({ state: 'landed', shown_state: 'landed' }), 'not_landed'), false);
  assert.equal(rowMatchesFilter(row({ state: 'no_changes', shown_state: 'no_changes' }), 'not_landed'), false);
  assert.equal(rowMatchesFilter(undefined, 'landed'), false);
});

test('a pasted PR link must be an http(s) URL', () => {
  assert.equal(prLinkFrom('  https://github.com/a/b/pull/1 '), 'https://github.com/a/b/pull/1');
  assert.equal(prLinkFrom('javascript:alert(1)'), '');
  assert.equal(prLinkFrom('github.com/a/b/pull/1'), '');
});

test('adding a repo to a project offers its URL, your other repos, then what you typed', async () => {
  const { repoAddOptions } = await import('../src/ui/components/delivery/ProjectRepos.tsx');
  const mine = { repo_id: 'repo_a', name: 'acme/app', vcs: 'git', remote_url: 'https://github.com/acme/app', clone_url: 'git@github.com:acme/app.git', default_branch: 'main', project_ids: ['p_other'] };
  const here = { ...mine, repo_id: 'repo_b', name: 'acme/here', clone_url: 'https://github.com/acme/here', project_ids: ['p1'] };
  const opts = repoAddOptions([mine, here], 'p1', 'https://github.com/acme/site', '/srv/repo');
  assert.deepEqual(opts.map((o) => o.value), ['new:https://github.com/acme/site', 'repo_a', 'new:/srv/repo']);
  // The project's URL that is already a repo is not offered as new.
  assert.deepEqual(repoAddOptions([mine, here], 'p1', 'https://github.com/acme/here', '').map((o) => o.value), ['repo_a']);
});

test('a typed destination is checked like a branch name', async () => {
  const { deliveryRefHint } = await import('../src/ui/components/delivery/deliveryModel.ts');
  assert.equal(deliveryRefHint(''), "The repo's default branch");
  assert.equal(deliveryRefHint('a b'), 'Not a valid branch name');
  assert.equal(deliveryRefHint('release/1.0'), 'A branch that does not exist yet is created by the first merge');
});

test('a PR closed without merging warns that approving will not land the work', () => {
  const pr = { pr_id: 'pr_1', number: 9, url: 'https://github.com/acme/app/pull/9', title: 'T', state: 'closed' as const };
  assert.match(closedPrWarning(row({ state: 'attention', pr })) || '', /^PR #9 was closed without merging, so approving will not land this work\. Use Retry merge/);
  assert.match(closedPrWarning(row({ state: 'pushed', pr: { ...pr, number: 0 } })) || '', /^Its PR was closed/);
  assert.equal(closedPrWarning(row({ state: 'pushed', pr: { ...pr, state: 'open' } })), null);
  assert.equal(closedPrWarning(row({ state: 'landed', pr })), null);
  assert.equal(closedPrWarning(row({ state: 'no_changes', pr })), null);
  assert.equal(closedPrWarning(row({ pr: null })), null);
  assert.equal(closedPrWarning(null), null);
});

test('a task still working in an open PR reads as In PR', () => {
  const pr = { pr_id: 'pr_1', number: 4, url: 'https://github.com/acme/app/pull/4', title: 'T', state: 'open' as const };
  assert.equal(shownLabel(row({ state: 'working', shown_state: 'in_pr', pr })), 'In PR #4');
});
