import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  canExpand, chainVerdict, groupSummary, hiddenForQuery, isStale, rightSlot, shortAge, withIndicators,
} from '../src/ui/components/shell/sidebarChainModel.ts';
import { normalizeChainIndicators, normalizeChainSidebarAgent } from '../src/ui/api/endpoints/chainIndicators.ts';
import type { ChainIndicators } from '../src/ui/api/endpoints/chainIndicators.ts';

const NOW = Date.parse('2026-12-10T12:00:00Z');
const tasks = { total: 0, done: 0, inReview: 0, inProgress: 0, ready: 0, backlog: 0, blocked: 0, cancelled: 0 };
const ind = (over: Partial<ChainIndicators> & { t?: Partial<typeof tasks> } = {}): ChainIndicators => ({
  chainId: 'c', needsYou: 0, agentsRunning: 0, agentsStopped: 0, unread: 0, unreadOther: 0, toLand: 0, artifacts: 0, prs: 0,
  lastActivityAt: '2026-12-10T11:56:00Z', ...over, tasks: { ...tasks, ...over.t },
});

test('the glyph is the most urgent state, in a fixed order', () => {
  assert.equal(chainVerdict(undefined), 'idle');
  assert.equal(chainVerdict(ind({ needsYou: 1, t: { total: 2, blocked: 1 } })), 'needs_you');
  assert.equal(chainVerdict(ind({ agentsRunning: 2, t: { total: 2, blocked: 1, ready: 1 } })), 'blocked');
  assert.equal(chainVerdict(ind({ agentsStopped: 2, t: { total: 2, ready: 1 } })), 'stalled', 'work waiting, nobody running');
  assert.equal(chainVerdict(ind({ agentsRunning: 1, t: { total: 2, ready: 1 } })), 'running');
  assert.equal(chainVerdict(ind({ t: { total: 3, done: 2, cancelled: 1 } })), 'done');
  assert.equal(chainVerdict(ind({ t: { total: 1, inReview: 1 } })), 'idle', 'in review waits on reviewers, not a stall');
  assert.equal(chainVerdict(ind()), 'idle');
});

test('one right slot: coordinator unread, else unread inside, else age', () => {
  assert.deepEqual(rightSlot(ind({ unread: 3, unreadOther: 2 }), '', NOW), { kind: 'unread', count: 3 });
  assert.deepEqual(rightSlot(ind({ unreadOther: 2 }), '', NOW), { kind: 'unread_inside' });
  assert.deepEqual(rightSlot(ind(), '', NOW), { kind: 'time', text: '4m' });
  assert.deepEqual(rightSlot(undefined, '2026-12-08T12:00:00Z', NOW), { kind: 'time', text: '2d' });
  assert.equal(shortAge('2026-12-10T11:59:30Z', NOW), 'now');
  assert.equal(shortAge('2026-11-01T12:00:00Z', NOW), '5w');
  assert.equal(shortAge('bad', NOW), '');
  assert.equal(isStale('2026-12-01T00:00:00Z', NOW), true);
  assert.equal(isStale('2026-12-09T00:00:00Z', NOW), false);
});

test('grouping and filters drop what they make constant', () => {
  const q = (mode: any, filters: any[] = []) => ({ mode, filters, projects: [] });
  assert.deepEqual(hiddenForQuery(q('none'), 'all'), { landMark: false });
  assert.deepEqual(hiddenForQuery(q('none', ['pending']), 'all'), { landMark: true });
  assert.deepEqual(hiddenForQuery(q('pending'), 'pending'), { landMark: true });
  assert.deepEqual(hiddenForQuery(q('pending'), 'no_pending'), { landMark: false });
  assert.deepEqual(hiddenForQuery(q('project', ['active_agents']), 'project:p'), { landMark: false });
});

test('group summaries name what needs a look, at most two parts', () => {
  assert.equal(groupSummary([ind({ needsYou: 1 }), ind({ toLand: 2 }), ind({ toLand: 1, needsYou: 1 })]), '2 need you · 2 to land');
  assert.equal(groupSummary([ind({ t: { total: 1, blocked: 1 } }), ind({ agentsStopped: 1, t: { total: 1, ready: 1 } })]), '1 blocked · 1 stalled');
  assert.equal(groupSummary([ind(), undefined]), '');
});

test('a row expands only when there is someone besides the coordinator', () => {
  assert.equal(canExpand(undefined), false);
  assert.equal(canExpand(ind({ agentsRunning: 1 })), false);
  assert.equal(canExpand(ind({ agentsRunning: 1, agentsStopped: 1 })), true);
  assert.equal(canExpand(ind({ unreadOther: 1 })), true);
});

test('fresh indicators patch rows in place and keep identity when nothing changed', () => {
  const rows = [{ chainId: 'a', indicators: ind({ chainId: 'a' }) }, { chainId: 'b' }];
  assert.equal(withIndicators(rows, new Map()), rows);
  const next = withIndicators(rows, new Map([['b', ind({ chainId: 'b', unread: 1 })]]));
  assert.notEqual(next, rows);
  assert.equal(next[0], rows[0]);
  assert.equal(next[1].indicators?.unread, 1);
});

test('the wire mirrors normalize and reject malformed rows', () => {
  const row = normalizeChainIndicators({ chain_id: 'c', tasks: { total: 2, in_review: 1, in_progress: -3 }, needs_you: 1, agents_running: '2', unread: 4.7, unread_other: 'x', to_land: 1, last_activity_at: 't' });
  assert.equal(row?.tasks.inReview, 1);
  assert.equal(row?.tasks.inProgress, 0);
  assert.equal(row?.agentsRunning, 2);
  assert.equal(row?.unread, 4);
  assert.equal(row?.unreadOther, 0);
  assert.equal(normalizeChainIndicators({ tasks: {} }), undefined);
  assert.equal(normalizeChainSidebarAgent({ agent_instance_id: 'i', running: 'yes', coordinator: true })?.running, false);
  assert.equal(normalizeChainSidebarAgent({}), undefined);
});

test('groupSummaryText keeps the two most urgent counts', async () => {
  const { groupSummaryText } = await import('../src/ui/components/shell/sidebarChainModel.ts');
  assert.equal(groupSummaryText({ needsYou: 0, blocked: 3, stalled: 1, toLand: 2, partial: false }), '3 blocked · 1 stalled');
  assert.equal(groupSummaryText({ needsYou: 0, blocked: 0, stalled: 0, toLand: 0, partial: false }), '');
});
