// Chain panel beside the conversation: needs-you cards, running agents, progress
// without cancelled tickets, and the overview button's badge.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_chain_side_panel_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  chainAgents,
  chainPanelProgress,
  needsYouItems,
  overviewBadge,
  overviewButtonLabel,
} from '../src/ui/components/chat/chainPanelModel.ts';
import { isChainPanelOpen, setChainPanelOpen, toggleChainPanel } from '../src/ui/components/chat/chainPanelState.ts';
import type { TaskLeaseWire, TaskWire } from '../src/ui/api/taskWire.ts';

function lease(holder: string, kind: 'work' | 'review'): TaskLeaseWire {
  return {
    lease_id: `lease_${holder}_${kind}`,
    kind,
    holder_instance_id: holder,
    attempt_no: 1,
    bridge_id: '',
    granted_at: '',
    confirmed_at: '',
    expires_at: '',
    hard_deadline_at: '',
    delivery: '',
  };
}

function makeTask(id: string, overrides: Partial<TaskWire> = {}): TaskWire {
  return {
    task_id: id,
    chain_id: 'chain-1',
    title: `Title ${id}`,
    publish_state: 'published',
    state: 'backlog',
    kind: 'task',
    priority: 'P2',
    attempt_no: 1,
    bridge_id: '',
    brief: null,
    blocked_on: null,
    requires_user_approval: false,
    ready_since: '',
    leases: [],
    ...overrides,
  } as TaskWire;
}

test('progress leaves cancelled tickets out: 10 tickets, 4 cancelled, 3 done is 3/6', () => {
  const tasks = [
    ...[0, 1, 2].map((i) => makeTask(`d${i}`, { state: 'done' })),
    ...[0, 1, 2, 3].map((i) => makeTask(`c${i}`, { state: 'cancelled' })),
    makeTask('w', { state: 'in_progress' }),
    makeTask('r', { state: 'in_review' }),
    makeTask('b', { state: 'backlog' }),
  ];
  assert.deepEqual(chainPanelProgress(tasks), { done: 3, total: 6, inFlight: 2 });
});

test('needs-you cards: reviews before decisions before drafts; finished tickets never show', () => {
  const review = makeTask('review', { state: 'in_review', requires_user_approval: true, updated_at: '2026-12-01T10:00:00Z' });
  const answer = makeTask('answer', { state: 'in_progress', blocked_on: { kind: 'human', reason: 'question' } as any, updated_at: '2026-12-02T10:00:00Z' });
  const draft = makeTask('draft', { publish_state: 'draft', updated_at: '2026-12-03T10:00:00Z' });
  const done = makeTask('done', { state: 'done', requires_user_approval: true });
  const quiet = makeTask('quiet', { state: 'in_progress', leases: [lease('inst-a', 'work')] });
  const items = needsYouItems([draft, quiet, answer, done, review]);
  assert.deepEqual(items.map((i) => [i.task.task_id, i.ask]), [['review', 'review'], ['answer', 'answer'], ['draft', 'publish']]);
});

test('running agents come from leases; members without one are idle', () => {
  const work = makeTask('work', { state: 'in_progress', attempt_no: 2, leases: [lease('inst-a', 'work')] });
  const rev = makeTask('rev', { state: 'in_review', leases: [lease('inst-b', 'review')] });
  const { running, idle } = chainAgents(
    [
      { agentInstanceId: 'inst-a', displayName: 'soloist #66', runtimeStatus: 'running' },
      { agent_instance_id: 'inst-b', display_name: 'reviewer #7' },
      { agentInstanceId: 'inst-c', displayName: 'gpt-sol2 #9', runtimeStatus: 'idle' },
    ],
    [work, rev],
  );
  assert.deepEqual(running.map((a) => [a.name, a.current.task.task_id, a.current.kind, a.attemptLabel]), [
    ['soloist #66', 'work', 'work', 'Attempt 2'],
    ['reviewer #7', 'rev', 'review', 'Reviewing'],
  ]);
  assert.deepEqual(idle, [{ instanceId: 'inst-c', name: 'gpt-sol2 #9', status: 'idle' }]);
});

test('overview badge: needs-you count first, else agents working, else nothing', () => {
  assert.deepEqual(overviewBadge(2, 3), { count: 2, tone: 'attention' });
  assert.deepEqual(overviewBadge(0, 3), { count: 3, tone: 'running' });
  assert.equal(overviewBadge(0, 0), null);
  assert.equal(overviewButtonLabel(false, { count: 1, tone: 'attention' }), 'Show chain overview (1 needs you)');
  assert.equal(overviewButtonLabel(true, { count: 2, tone: 'running' }), 'Hide chain overview (2 agents working)');
  assert.equal(overviewButtonLabel(true, null), 'Hide chain overview');
});

test('panel open state: desktop and mobile toggle independently', () => {
  setChainPanelOpen(false, true);
  setChainPanelOpen(true, false);
  toggleChainPanel(true);
  assert.equal(isChainPanelOpen(true), true);
  assert.equal(isChainPanelOpen(false), true, 'desktop unaffected');
  toggleChainPanel(false);
  assert.equal(isChainPanelOpen(false), false);
  assert.equal(isChainPanelOpen(true), true, 'mobile unaffected');
});
