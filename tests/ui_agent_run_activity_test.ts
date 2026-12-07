import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { configureStore } from '@reduxjs/toolkit';
import reducer, { AGENT_RUN_ROWS_PER_INSTANCE, AGENT_RUN_STALE_MS, agentRunEventReceived, agentRunOutcome,
  parseAgentRunEvent, type AgentRunActivityState } from '../src/ui/store/agentRunActivitySlice.ts';
import { heimdallApi } from '../src/ui/api/heimdallApi.ts';
import { handleUserWsEvent } from '../src/ui/api/wsInvalidation.ts';

// Phase 6: best-effort agent_run lifecycle rows. The user-WS agent_run_event frame
// feeds an ephemeral slice only; it never touches the RTK cache or the network.

const RUN = 'run_0123456789abcdef_0123456789ab';
const NOW = Date.now();
const started = (over: any = {}) => ({ type: 'agent_run_event', phase: 'started', run_id: RUN,
  agent_instance_id: 'inst_a', bridge_id: 'brg_0123456789abcdef', status: 'running', summary: 'npm test',
  started_unix_ms: NOW, ...over });
const exited = (over: any = {}) => started({ phase: 'exited', status: 'exited', summary: undefined,
  finished_unix_ms: NOW + 300, exit_code: 0, ...over });

const rows = (state: AgentRunActivityState, id = 'inst_a') => state.byInstance[id] || {};
const apply = (state: AgentRunActivityState | undefined, raw: any) => {
  const ev = parseAgentRunEvent(raw);
  assert.ok(ev, 'event parses: ' + JSON.stringify(raw));
  return reducer(state, agentRunEventReceived(ev!));
};

test('parseAgentRunEvent accepts only the published shape', () => {
  assert.ok(parseAgentRunEvent(started()));
  assert.ok(parseAgentRunEvent(exited({ status: 'failed_bridge_restart', exit_code: undefined })));
  for (const bad of [
    null, { ...started(), type: 'agent_output' }, started({ phase: 'output' }), started({ run_id: 'sh_123' }),
    started({ run_id: '../run' }), started({ agent_instance_id: 'agt_x' }), started({ status: 'exited' }),
    exited({ status: 'running' }), exited({ status: 'mystery' }),
  ]) assert.equal(parseAgentRunEvent(bad), null, JSON.stringify(bad));
  const long = parseAgentRunEvent(started({ summary: 'x'.repeat(2000), exit_code: 'nope' }))!;
  assert.equal(long.summary.length, 512, 'summary is bounded');
  assert.equal(long.exit_code, null);
});

test('rows: start, exit keeps the start summary, duplicates and late starts change nothing', () => {
  let state = apply(undefined, started());
  assert.equal(rows(state)[RUN].status, 'running');
  assert.equal(rows(state)[RUN].summary, 'npm test');
  const again = apply(state, started({ summary: 'other' }));
  assert.equal(again, state, 'a duplicate start is a no-op');

  state = apply(state, exited({ exit_code: 2 }));
  const row = rows(state)[RUN];
  assert.deepEqual([row.status, row.exit_code, row.summary, row.started_at_ms, row.finished_at_ms], ['exited', 2, 'npm test', NOW, NOW + 300]);
  assert.equal(agentRunOutcome(row), 'failed', 'a non-zero exit is a failure');
  assert.equal(apply(state, exited({ exit_code: 0 })), state, 're-sent exit reports keep the first outcome');
  assert.equal(apply(state, started()), state, 'a start that arrives after its exit cannot resurrect the row');

  // An exit with no start seen (relayed run, lost frame) still makes a finished row.
  const orphan = apply(undefined, exited({ remote: true, started_unix_ms: undefined }));
  assert.equal(rows(orphan)[RUN].remote, true);
  assert.equal(rows(orphan)[RUN].started_at_ms, NOW + 300);
});

test('rows are bounded per instance and stale running rows are forgotten', () => {
  let state: AgentRunActivityState | undefined;
  for (let i = 0; i < AGENT_RUN_ROWS_PER_INSTANCE + 4; i++) {
    state = apply(state, started({ run_id: 'run_0123456789abcdef_' + i.toString(16).padStart(12, '0'), started_unix_ms: NOW + i }));
  }
  assert.equal(Object.keys(rows(state!)).length, AGENT_RUN_ROWS_PER_INSTANCE);
  assert.ok(!rows(state!)['run_0123456789abcdef_000000000000'], 'the oldest row went first');

  const previousNow = Date.now;
  try {
    Date.now = () => NOW + AGENT_RUN_STALE_MS + 60_000;
    state = apply(state, started({ run_id: 'run_0123456789abcdef_ffffffffffff', started_unix_ms: Date.now() }));
  } finally { Date.now = previousNow; }
  assert.deepEqual(Object.keys(rows(state!)), ['run_0123456789abcdef_ffffffffffff'], 'runs whose exit was lost age out');
});

test('agentRunOutcome maps every status onto success, failure or neutral', () => {
  const cases: Array<[string, number | null, string]> = [
    ['exited', 0, 'exited'], ['exited', 1, 'failed'], ['exited', null, 'finished'], ['killed', null, 'killed'],
    ['timed_out', null, 'failed'], ['failed', null, 'failed'], ['failed_bridge_restart', null, 'failed'],
    ['running', null, 'interrupted'],
  ];
  for (const [status, exit_code, want] of cases) assert.equal(agentRunOutcome({ status, exit_code }), want, status);
});

test('agent_run_event on the user WS updates the slice only: no RTK invalidation, no fetch', async () => {
  const previousFetch = globalThis.fetch;
  let requests = 0;
  globalThis.fetch = (async () => { requests++; throw new Error('Unexpected REST request'); }) as any;
  try {
    const store = configureStore({
      reducer: { agentRunActivity: reducer, [heimdallApi.reducerPath]: heimdallApi.reducer },
      middleware: (gdm) => gdm().concat(heimdallApi.middleware),
    });
    const seen: string[] = [];
    const dispatch = (action: any) => {
      if (action && typeof action === 'object') seen.push(action.type);
      return store.dispatch(action);
    };
    handleUserWsEvent(dispatch, started());
    handleUserWsEvent(dispatch, exited({ exit_code: 1 }));
    handleUserWsEvent(dispatch, started({ run_id: 'not-a-run' }));
    await new Promise((resolve) => setTimeout(resolve, 200)); // past INVALIDATION_COALESCE_MS
    assert.deepEqual(seen, ['agentRunActivity/agentRunEventReceived', 'agentRunActivity/agentRunEventReceived']);
    assert.ok(!seen.some((type) => type.startsWith(heimdallApi.reducerPath)), 'no tag invalidation');
    assert.equal(requests, 0, 'no GET /shells (or any other) refetch');
    const row = (store.getState() as any).agentRunActivity.byInstance.inst_a[RUN];
    assert.equal(row.status, 'exited');
    assert.equal(row.exit_code, 1);
    store.dispatch(heimdallApi.util.resetApiState());
  } finally {
    globalThis.fetch = previousFetch;
  }
});
