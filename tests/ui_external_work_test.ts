import test from 'node:test';
import assert from 'node:assert/strict';
import { externalWorkStatus, lastExternalSession, pendingTakeoverStop, staffingRuntime } from '../src/ui/components/tasks/externalWork.ts';
import { needsYouHeadline, upNextContext } from '../src/ui/components/tasks/ticketModel.ts';

const fleets: any[] = [
  { agent_id: 'agt_ext', runner: 'external' },
  { agent_id: 'agt_bridge', runner: 'bridge' },
];
const task = (over: any) => ({ task_id: 't1', state: 'ready', brief: { assignee: 'agt_ext' }, leases: [], ...over }) as any;

test('external work: an external-runner assignee with no claim waits for a session', () => {
  const s = externalWorkStatus(task({}), fleets);
  assert.deepEqual(s, { holderInstanceId: '', waiting: true, stage: 'waiting', externalHolder: false, bridgeWorking: false });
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

test('external work: the ticket says what the work is doing now', () => {
  assert.equal(externalWorkStatus(task({ state: 'in_review', leases: [{ kind: 'work', holder_instance_id: 'inst_x', bridge_id: '', phase: 'waiting' }] }), fleets)?.stage, 'in_review');
  const bridge = externalWorkStatus(task({ state: 'in_progress', leases: [{ kind: 'work', holder_instance_id: 'inst_b', bridge_id: 'br_1', phase: 'active' }] }), fleets);
  assert.equal(bridge?.stage, 'bridge_holder');
  assert.equal(bridge?.externalHolder, false);
  assert.equal(bridge?.bridgeWorking, true);
  const parked = externalWorkStatus(task({ state: 'ready', leases: [{ kind: 'work', holder_instance_id: 'inst_b', bridge_id: 'br_1', phase: 'waiting' }] }), fleets);
  assert.equal(parked?.stage, 'bridge_holder');
  assert.equal(parked?.bridgeWorking, false);
  const ext = externalWorkStatus(task({ state: 'in_progress', leases: [{ kind: 'work', holder_instance_id: 'inst_x', bridge_id: '', phase: 'active' }] }), fleets);
  assert.equal(ext?.stage, 'external');
  assert.equal(ext?.externalHolder, true);
  assert.equal(externalWorkStatus(task({}), fleets)?.stage, 'waiting');
});

test('board: a ready external ticket says it waits for an external agent', () => {
  const t = task({});
  const names: any = { agent: (id: string) => (id === 'agt_ext' ? 'Builder' : ''), participant: () => '', instance: () => '' };
  assert.equal(upNextContext(t, new Map(), [t], names, new Set(['agt_ext'])), 'External agent · waiting for a session to take it · Builder');
  assert.equal(upNextContext(t, new Map(), [t], names), 'Ready for Builder');
  assert.match(needsYouHeadline([t], new Map(), new Set(['agt_ext'])).subtitle, /waiting for an external agent/);
});

test('external work: the last external session is the newest bridge-less work grant', () => {
  const events = [
    { event_id: 1, kind: 'lease_granted', payload: { kind: 'work', instance_id: 'inst_old', bridge_id: '' } },
    { event_id: 2, kind: 'lease_granted', payload: { kind: 'review', instance_id: 'inst_reviewer' } },
    { event_id: 3, kind: 'lease_granted', payload: { kind: 'work', instance_id: 'inst_bridge', bridge_id: 'brg_a' } },
    { event_id: 4, kind: 'lease_granted', payload: { kind: 'work', instance_id: 'inst_new' } },
    { event_id: 5, kind: 'handoff', payload: { instance_id: 'inst_other' } },
  ];
  assert.equal(lastExternalSession(events), 'inst_new');
  assert.equal(lastExternalSession(events.slice(1, 3)), '');
  assert.equal(lastExternalSession([]), '');
});

test('external work: a takeover waits while the bridge stop is unconfirmed', () => {
  const req = { kind: 'ownership_stop_requested', payload: { instance_id: 'inst_b', run_count: 1, command_id: 'cmd_1' } };
  const ok = { kind: 'ownership_stop_confirmed', payload: { instance_id: 'inst_b', run_count: 1, command_id: 'cmd_1' } };
  assert.equal(pendingTakeoverStop([req]), true);
  assert.equal(pendingTakeoverStop([req, ok]), false);
  assert.equal(pendingTakeoverStop([ok, req]), false); // newest-first lists fold the same
  assert.equal(pendingTakeoverStop([req, req, ok]), false); // a repeated request is one stop
  assert.equal(pendingTakeoverStop([]), false);
});
