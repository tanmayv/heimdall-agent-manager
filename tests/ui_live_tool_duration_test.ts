// formatToolDuration: the elapsed/final duration on each live tool row.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_live_tool_duration_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';

const { formatToolDuration } = await import('../src/ui/components/extension/LiveToolActivity.tsx');

function check(cases: Array<[number, string]>) {
  for (const [ms, expected] of cases) assert.equal(formatToolDuration(ms), expected, `${ms} ms`);
}

test('under a second shows whole milliseconds, and clock skew never shows a negative', () => {
  check([[-10, '0 ms'], [0, '0 ms'], [1, '1 ms'], [37, '37 ms'], [999, '999 ms']]);
});

test('under a minute shows seconds with one decimal', () => {
  check([[1000, '1.0 s'], [1234, '1.2 s'], [10_000, '10.0 s'], [59_900, '59.9 s']]);
});

test('a minute or more shows whole minutes and seconds', () => {
  check([[60_000, '1m 0s'], [61_999, '1m 1s'], [119_999, '1m 59s'], [120_000, '2m 0s'], [3_599_999, '59m 59s']]);
});

test('a value just below a unit boundary never rounds up to a full unit', () => {
  check([[999.5, '999 ms'], [999.9, '999 ms'], [59_949, '59.9 s'], [59_950, '59.9 s'], [59_999, '59.9 s']]);
});
