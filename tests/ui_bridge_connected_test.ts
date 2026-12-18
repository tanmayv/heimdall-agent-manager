import { test } from 'node:test';
import assert from 'node:assert/strict';

import { isBridgeConnected } from '../src/ui/utils/bridgeConnected.ts';

test('isBridgeConnected reads only the Hub runtime_connected flag', () => {
  assert.equal(isBridgeConnected({ runtime_connected: true }), true);
  assert.equal(isBridgeConnected({ status: 'online', runtime_connected: true } as any), true);
  // A stale-online row (stored status online, no live connection) is not connected.
  assert.equal(isBridgeConnected({ status: 'online', runtime_connected: false } as any), false);
  // No lenient fallback to the status word.
  assert.equal(isBridgeConnected({ status: 'online' } as any), false);
  assert.equal(isBridgeConnected({ status: 'connected' } as any), false);
  assert.equal(isBridgeConnected({ runtime_status: 'online' } as any), false);
  // Only a real boolean true counts.
  assert.equal(isBridgeConnected({ runtime_connected: 'true' }), false);
  assert.equal(isBridgeConnected({ runtime_connected: 1 }), false);
  assert.equal(isBridgeConnected({}), false);
  assert.equal(isBridgeConnected(null), false);
  assert.equal(isBridgeConnected(undefined), false);
});
