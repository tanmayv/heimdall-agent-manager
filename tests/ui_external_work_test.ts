import test from 'node:test';
import assert from 'node:assert/strict';
import { externalWorkStatus, staffingRuntime } from '../src/ui/components/tasks/externalWork.ts';

const fleets: any[] = [
  { agent_id: 'agt_ext', runner: 'external' },
  { agent_id: 'agt_bridge', runner: 'bridge' },
];
const task = (over: any) => ({ task_id: 't1', state: 'ready', brief: { assignee: 'agt_ext' }, leases: [], ...over }) as any;

test('external work: an external-runner assignee with no claim waits for a session', () => {
  const s = externalWorkStatus(task({}), fleets);
  assert.deepEqual(s, { holderInstanceId: '', waiting: true });
});

test('external work: the work claim holder is the session to link', () => {
  const s = externalWorkStatus(task({ state: 'in_progress', leases: [{ kind: 'work', holder_instance_id: 'inst_x', phase: 'active' }] }), fleets);
  assert.equal(s?.holderInstanceId, 'inst_x');
  assert.equal(s?.waiting, false);
});

test('external work: bridge rows, unassigned and finished tasks are not external work', () => {
  assert.equal(externalWorkStatus(task({ brief: { assignee: 'agt_bridge' } }), fleets), null);
  assert.equal(externalWorkStatus(task({ brief: {} }), fleets), null);
  assert.equal(externalWorkStatus(task({ state: 'done' }), fleets), null);
});

// Switching a row to external agents (or editing its capacity) must not clear
// its provider and model: the fleet PUT replaces what it is not sent.
test('a staffing save repeats the row runtime', () => {
  assert.deepEqual(staffingRuntime({ agent_id: 'agt_a', capacity: 1, provider: 'codex', model: 'gpt-5', provider_profile: 'work' } as any), { provider: 'codex', model: 'gpt-5', provider_profile: 'work' });
  assert.deepEqual(staffingRuntime({ agent_id: 'agt_a', capacity: 1 } as any), {});
});
