import test from 'node:test';
import assert from 'node:assert/strict';
import { composerRuntimeAction, type ComposerRuntimeInput } from '../src/ui/components/chat/composerRuntimeAction.ts';
import { runtimeActivityLine } from '../src/ui/components/chat/runtimeActivityModel.ts';

const base: ComposerRuntimeInput = { empty: true, agentInstanceId: 'i', needsStart: false, isStarting: false, runtimeStopping: false, operationBlocksInput: false, runtimeActionBusy: false, isWorking: false };
const kind = (over: Partial<ComposerRuntimeInput>) => composerRuntimeAction({ ...base, ...over });

test('anything to send keeps the Send button', () => {
  assert.equal(kind({ empty: false, isWorking: true }), null);
  assert.equal(kind({ agentInstanceId: '' }), null);
});

test('empty composer: working interrupts, idle stops, stopped starts, anything else force stops', () => {
  assert.equal(kind({ isWorking: true }), 'interrupt');
  assert.equal(kind({}), 'stop');
  assert.equal(kind({ needsStart: true }), 'start');
  assert.equal(kind({ blocked: true }), null, 'a blocked agent has nothing to stop');
  assert.equal(kind({ blocked: true, isStarting: true }), 'force_stop');
  assert.equal(kind({ isStarting: true }), 'force_stop');
  assert.equal(kind({ runtimeStopping: true }), 'force_stop');
  assert.equal(kind({ operationBlocksInput: true, isWorking: true }), 'force_stop');
  assert.equal(kind({ runtimeActionBusy: true, needsStart: true }), 'force_stop');
});

test('the interrupt shows as a step where Working… does, and its failure in amber', () => {
  const line = (interrupt: any) => runtimeActivityLine({ runtimeStatus: 'running', startupStatus: '', pending: null, lastResult: null, operation: null, operationJustFinished: false, interrupt });
  assert.deepEqual(line({ pending: true }), { key: 'interrupting', tone: 'progress', text: 'Interrupting…' });
  assert.equal(line({ pending: false, error: 'bridge offline' })?.text, "Couldn't interrupt the turn: bridge offline");
  assert.equal(line(null), null);
});
