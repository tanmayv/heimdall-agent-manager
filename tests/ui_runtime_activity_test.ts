import test from 'node:test';
import assert from 'node:assert/strict';
import { runtimeActivityLine, type RuntimeActivityInput } from '../src/ui/components/chat/runtimeActivityModel.ts';

const config = (over: any = {}) => ({ bridge_id: 'brg_a', bridge_label: 'riverwood', project_id: '', project_label: '', project_path: '', provider: 'antigravity', model: 'gemini-3.8', permission_mode: '', ...over });
const op = (phase: string, over: any = {}) => ({
  operation_id: 'op1', agent_instance_id: 'i', conversation_id: 'c', idempotency_key: 'k', revision: 1, phase,
  source: config(), destination: config({ provider: 'codex', model: 'gpt-5.5', bridge_id: 'brg_b', bridge_label: 'dawnstar' }),
  source_stopped: false, destination_committed: false, failure_code: '', failure_message: '', ...over,
}) as any;
const line = (over: Partial<RuntimeActivityInput>) => runtimeActivityLine({ runtimeStatus: 'running', startupStatus: '', pending: null, lastResult: null, operation: null, operationJustFinished: false, ...over });

test('start, stop and restart are separate steps, each in progress', () => {
  assert.equal(line({}), null, 'nothing to say while running');
  assert.deepEqual(line({ runtimeStatus: 'stopped', pending: 'start' }), { key: 'starting', tone: 'progress', text: 'Starting agent…' });
  assert.equal(line({ startupStatus: 'starting' })?.text, 'Starting agent…');
  assert.equal(line({ runtimeStatus: 'stopping' })?.text, 'Stopping agent…');
  assert.equal(line({ pending: 'restart' })?.text, 'Stopping agent…');
  assert.equal(line({ pending: 'force_stop' })?.text, 'Force stopping…');
});

test('a switch walks queued (cancellable, Restart now), stopping, starting, then Now on for a moment', () => {
  const queued = line({ operation: op('waiting_for_idle') })!;
  assert.equal(queued.text, 'Switching to Codex · gpt-5.5 after this turn');
  assert.equal(queued.cancellable, true);
  assert.equal(queued.action?.id, 'restart_now');
  assert.equal(line({ operation: op('stopping') })?.text, 'Stopping Antigravity on riverwood…');
  assert.equal(line({ operation: op('launching', { source_stopped: true }) })?.text, 'Starting Codex · gpt-5.5 on dawnstar…');
  assert.equal(line({ operation: op('ready', { source_stopped: true }), operationJustFinished: true })?.text, 'Now on Codex · gpt-5.5 on dawnstar');
  assert.equal(line({ operation: op('ready', { source_stopped: true }) }), null, 'gone after a few seconds');
  assert.equal(line({ operation: op('failed', { failure_code: 'cancelled' }) }), null, 'a cancelled change says nothing');
  assert.equal(line({ operation: op('stopping') })?.cancellable, undefined, 'only a queued change can be called off');
});

test('a permission-only change is named as such', () => {
  const perm = { source: config({ permission_mode: 'ask' }), destination: config({ permission_mode: 'yolo' }) };
  assert.equal(line({ operation: op('waiting_for_idle', perm) })?.text, 'Turning on bypass permissions after this turn');
  assert.equal(line({ operation: op('launching', { ...perm, source_stopped: true }) })?.text, 'Starting agent with bypass permissions…');
  assert.equal(line({ operation: op('ready', perm), operationJustFinished: true })?.text, 'Bypass permissions on');
});

test('failures are amber with the one action that helps', () => {
  const unconfirmed = line({ operation: op('failed', { failure_code: 'stop_timeout' }) })!;
  assert.deepEqual([unconfirmed.tone, unconfirmed.text, unconfirmed.action?.id], ['warning', "Couldn't confirm the old run stopped", 'force_stop']);
  const recovery = line({ operation: op('recovery_required', { source_stopped: true, failure_message: 'bridge offline' }) })!;
  assert.deepEqual([recovery.text, recovery.action?.id], ["Couldn't switch to Codex · gpt-5.5: bridge offline", 'retry']);
  assert.equal(line({ operation: op('failed', { failure_code: 'force_stopping' }) })?.tone, 'progress');
  const start = line({ runtimeStatus: 'stopped', lastResult: { action: 'start', result: { status: 'failed', error: null, message: 'Bridge offline' } } })!;
  assert.deepEqual([start.tone, start.text, start.action?.id], ['warning', "Couldn't start the agent: Bridge offline", 'try_again']);
});

test('an agent whose provider is signed out says so, where, and what to do', () => {
  const lastError = { cause: 'acp_auth_required', fault_kind: 'auth_required' };
  const said = line({ runtimeStatus: 'blocked', lastError, provider: 'pi', bridgeLabel: 'MacBook' })!;
  assert.match(said.text, /is not signed in on MacBook\. Sign in there, then restart the agent/);
  assert.equal(said.tone, 'warning');
  assert.equal(said.action?.id, 'restart');
  assert.equal(line({ runtimeStatus: 'running', lastError }), null, 'an old error says nothing once it runs');
  assert.equal(line({ runtimeStatus: 'blocked', lastError, pending: 'restart' })?.text, 'Stopping agent…');
  assert.equal(line({ runtimeStatus: 'failed', lastError: { cause: 'spawn_failed' } }), null);
});
