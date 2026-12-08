// REQ-AS-4 (UI mirror): hasLegacyMemoryScope matches the hub's memory_scope_is_legacy.
// A memory with at most one project, one role and one agent, and no bridge, is the
// simplified scope and edits in place; anything wider needs a migration card.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_memory_scope_model_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { hasLegacyMemoryScope } from '../src/ui/components/memory/memoryModel.ts';

const scope = (over: Partial<Record<'agentIds' | 'bridgeIds' | 'projectIds' | 'templateIds', string[]>> = {}) => ({
  agentIds: [], bridgeIds: [], projectIds: [], templateIds: [], ...over,
});

test('single-value project, role and agent scopes are not legacy', () => {
  assert.equal(hasLegacyMemoryScope(scope()), false, 'global');
  assert.equal(hasLegacyMemoryScope(scope({ agentIds: ['agt_a'] })), false, 'global + one agent');
  assert.equal(hasLegacyMemoryScope(scope({ projectIds: ['proj_a'], templateIds: ['tmpl_a'], agentIds: ['agt_a'] })), false,
    'project + role + agent');
});

test('multi-value dimensions and any bridge stay legacy', () => {
  assert.equal(hasLegacyMemoryScope(scope({ agentIds: ['agt_a', 'agt_b'] })), true, 'two agents');
  assert.equal(hasLegacyMemoryScope(scope({ projectIds: ['proj_a', 'proj_b'] })), true, 'two projects');
  assert.equal(hasLegacyMemoryScope(scope({ templateIds: ['tmpl_a', 'tmpl_b'] })), true, 'two roles');
  assert.equal(hasLegacyMemoryScope(scope({ bridgeIds: ['brg_a'] })), true, 'one bridge');
  assert.equal(hasLegacyMemoryScope(scope({ agentIds: ['agt_a'], bridgeIds: ['brg_a'] })), true, 'agent + bridge');
});
