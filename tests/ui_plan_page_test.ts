import test from 'node:test';
import assert from 'node:assert/strict';
import { planRefFromPath } from '../src/ui/utils/artifactPage.ts';

test('a plan page path names the chain, ticket and attempt; anything else is not a plan page', () => {
  assert.deepEqual(planRefFromPath('/library/plans/chain_1/task%2F2/3'), { chainId: 'chain_1', taskId: 'task/2', attemptNo: 3 });
  assert.deepEqual(planRefFromPath('/library/plans/c/t/0/'), { chainId: 'c', taskId: 't', attemptNo: 0 });
  assert.equal(planRefFromPath('/library/plans/c/t'), null);
  assert.equal(planRefFromPath('/library/plans/c/t/x'), null);
  assert.equal(planRefFromPath('/library/artifacts/art_1'), null);
});
