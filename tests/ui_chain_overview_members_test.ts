// Chain overview: each member's current ticket comes from the v2 task wire
// (state + leases), work and review alike; legacy status/assignee_ref are gone.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_chain_overview_members_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { buildMemberCurrentTaskMap } from '../src/ui/components/chat/chainMemberTickets.ts';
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

const workTask = makeTask('task-work', { state: 'in_progress', leases: [lease('inst-worker', 'work')] });
const reviewTask = makeTask('task-review', {
  state: 'in_review',
  brief: { assignee: 'agt_worker', reviewers: ['agt_sec', 'agt_code'] },
  leases: [lease('inst-sec', 'review'), lease('inst-code', 'review')],
});

test('buildMemberCurrentTaskMap maps work and review lease holders across members', () => {
  const map = buildMemberCurrentTaskMap([workTask, reviewTask, makeTask('task-idle', { state: 'ready' })]);
  assert.deepEqual([...map.keys()].sort(), ['inst-code', 'inst-sec', 'inst-worker']);
  assert.equal(map.get('inst-worker')?.task.task_id, 'task-work');
  assert.equal(map.get('inst-worker')?.kind, 'work');
  assert.equal(map.get('inst-sec')?.task.task_id, 'task-review');
  assert.equal(map.get('inst-sec')?.kind, 'review');
  assert.equal(map.get('inst-code')?.kind, 'review');
  assert.equal('reviewRole' in (map.get('inst-sec') || {}), false, 'REQ-SCHED-6: a review lease has no role');
  assert.equal(map.get('inst-nobody'), undefined);
});

test('buildMemberCurrentTaskMap ignores legacy fields and terminal tasks; work beats review', () => {
  const legacy = makeTask('task-legacy', { status: 'in_progress', assignee_ref: { agent_instance_id: 'inst-legacy' } });
  const done = makeTask('task-done', { state: 'done', leases: [lease('inst-done', 'work')] });
  const alsoReviewing = makeTask('task-other', { state: 'in_review', leases: [lease('inst-worker', 'review')] });
  const map = buildMemberCurrentTaskMap([alsoReviewing, legacy, done, workTask]);
  assert.equal(map.has('inst-legacy'), false);
  assert.equal(map.has('inst-done'), false);
  assert.equal(map.get('inst-worker')?.task.task_id, 'task-work');
  assert.equal(map.get('inst-worker')?.kind, 'work');
});
