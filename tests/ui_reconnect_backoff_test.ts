import { test } from 'node:test';
import assert from 'node:assert/strict';
import { reconnectBackoffMs } from '../src/ui/api/reconnectBackoff.ts';

const CALL = { baseMs: 1_250, maxMs: 15_000 };

test('random 0 gives the bounded exponential ceiling', () => {
  assert.deepEqual([0, 1, 2, 3, 4, 5, 40].map((n) => reconnectBackoffMs(n, CALL, () => 0)),
    [1_250, 2_500, 5_000, 10_000, 15_000, 15_000, 15_000]);
  assert.deepEqual([0, 1, 2, 3].map((n) => reconnectBackoffMs(n, { baseMs: 1_000, maxMs: 5_000 }, () => 0)),
    [1_000, 2_000, 4_000, 5_000]);
});

test('equal jitter keeps every delay within [ceiling / 2, ceiling]', () => {
  for (let attempt = 0; attempt < 50; attempt++) {
    const ceiling = reconnectBackoffMs(attempt, CALL, () => 0);
    for (const r of [0, 0.25, 0.5, 0.999999, 1]) {
      const delay = reconnectBackoffMs(attempt, CALL, () => r);
      assert.ok(delay >= ceiling / 2 && delay <= ceiling, `attempt ${attempt} r ${r}: ${delay}`);
    }
  }
  assert.equal(reconnectBackoffMs(4, CALL, () => 1), 7_500);
});

test('bad inputs never escape the bounds', () => {
  for (const attempt of [-3, Number.NaN, Number.POSITIVE_INFINITY, 1e9]) {
    const delay = reconnectBackoffMs(attempt, CALL, () => 0);
    assert.ok(Number.isFinite(delay) && delay >= CALL.baseMs && delay <= CALL.maxMs, `attempt ${attempt}: ${delay}`);
  }
  for (const r of [-1, 2, Number.NaN]) {
    const delay = reconnectBackoffMs(2, CALL, () => r);
    assert.ok(delay >= 2_500 && delay <= 5_000, `random ${r}: ${delay}`);
  }
  const delay = reconnectBackoffMs(1, CALL);
  assert.ok(delay >= 1_250 && delay <= 2_500, 'defaults to Math.random');
});
