// Store-level memory bounds (REQ-MEM-UI-4, REQ-MEM-UI-5).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

test('REQ-MEM-UI-4: Redux DevTools are enabled only in development builds', () => {
  // store.ts reads import.meta.env (Vite), so the wiring is checked at the source.
  const source = readFileSync(new URL('../src/ui/store/store.ts', import.meta.url), 'utf8');
  const call = source.slice(source.indexOf('export const store = configureStore({'));
  assert.match(call.slice(0, 400), /devTools: import\.meta\.env\.DEV,/);
});

test('REQ-MEM-UI-5: completed tool-call identities are capped to the most recent entries', async () => {
  const { default: reducer, toolMembersSelected, toolStateReceived, COMPLETED_IDENTITY_CAP } =
    await import('../src/ui/store/toolActivitySlice.ts');
  const completion = (n: number) => ({
    call_id: `call_${n}`, source: 'provider' as const, tool_name: 'Bash', summary: 'ls', summary_truncated: false,
    duration_ms: 1, completed_at_ms: n, status: 'ok',
  });
  const snap = (revision: number, calls: number[]) => ({
    type: 'tool_activity_live' as const, instance_id: 'inst_a', agent_id: 'agt_a', display_name: 'a', chain_id: '',
    bridge_id: 'brg', epoch: 'ep1', run_count: 1, generation: 1, revision, active: [],
    completed_since_last: calls.map(completion), availability: 'ready' as const,
  });
  let state = reducer(undefined, toolMembersSelected(['inst_a']));
  let n = 0;
  for (let revision = 1; revision <= 300; revision++) {
    state = reducer(state, toolStateReceived(snap(revision, [n++, n++, n++]), { baseline: false, refresh: false }));
  }
  const ids = state.members.inst_a.completedIdentities!;
  assert.equal(COMPLETED_IDENTITY_CAP, 512);
  assert.equal(ids.length, COMPLETED_IDENTITY_CAP, '900 completions stay bounded');
  assert.equal(ids[ids.length - 1], JSON.stringify(['provider', `call_${n - 1}`]), 'the newest is kept');
  assert.ok(!ids.includes(JSON.stringify(['provider', 'call_0'])), 'the oldest is dropped');
});
