// REQ-MEM-UI-2: the shell terminal session registry kept every session's serialized screen
// and delta buffer forever: closeSession existed but nothing in production called it, and the
// map had no bound. Ended/killed sessions are now released and the map is an LRU.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import {
  MAX_SAVED_SESSIONS,
  TerminalSessionRegistry,
} from '../src/ui/components/shells/terminalSessionRegistry.ts';

test('closeSession removes the saved state, deltas and active mark', () => {
  const registry = new TerminalSessionRegistry();
  registry.registerActiveSession('sh_a');
  registry.saveSnapshot('sh_a', 'screen', 0, 80, 24);
  registry.bufferSessionDelta('sh_a', 'more output');
  assert.equal(registry.hasSessionState('sh_a'), true);
  registry.closeSession('sh_a');
  assert.equal(registry.hasSessionState('sh_a'), false);
  assert.equal(registry.isSessionActive('sh_a'), false);
  assert.equal(registry.consumeRestorationData('sh_a'), null);
  assert.equal(registry.size, 0);
});

test('the registry evicts the least recently used session past the cap', () => {
  const registry = new TerminalSessionRegistry(3);
  registry.saveSnapshot('sh_1', 's1', 0, 80, 24);
  registry.saveSnapshot('sh_2', 's2', 0, 80, 24);
  registry.bufferSessionDelta('sh_3', 'd3');
  // Touch sh_1 so sh_2 becomes the least recently used.
  assert.equal(registry.consumeRestorationData('sh_1')?.snapshot, 's1');
  registry.saveSnapshot('sh_4', 's4', 0, 80, 24);
  assert.equal(registry.size, 3);
  assert.equal(registry.hasSessionState('sh_2'), false, 'LRU entry evicted');
  for (const id of ['sh_1', 'sh_3', 'sh_4']) assert.equal(registry.hasSessionState(id), true, id);

  for (let i = 0; i < 50; i++) registry.bufferSessionDelta(`sh_bulk_${i}`, 'x');
  assert.equal(registry.size, 3, 'stays bounded under churn');
});

test('a mounted (active) session is not evicted from under its pane', () => {
  const registry = new TerminalSessionRegistry(2);
  registry.registerActiveSession('sh_live');
  registry.bufferSessionDelta('sh_live', 'pending');
  registry.saveSnapshot('sh_old', 'old', 0, 80, 24);
  registry.saveSnapshot('sh_new', 'new', 0, 80, 24);
  assert.equal(registry.hasSessionState('sh_live'), true);
  assert.equal(registry.hasSessionState('sh_old'), false);
  assert.equal(registry.size, 2);
});

test('the default cap is a small fixed number of sessions', () => {
  assert.equal(MAX_SAVED_SESSIONS, 8);
  const registry = new TerminalSessionRegistry();
  for (let i = 0; i < 40; i++) registry.saveSnapshot(`sh_${i}`, 'screen', 0, 80, 24);
  assert.equal(registry.size, MAX_SAVED_SESSIONS);
});

test('production closes ended and killed sessions', () => {
  const pane = readFileSync(new URL('../src/ui/components/shells/ShellTerminalPane.tsx', import.meta.url), 'utf8');
  assert.match(pane, /isExplicitlyClosedRef\.current = sessionEnded;/);
  assert.match(pane, /if \(sessionEnded\) terminalSessionRegistry\.closeSession\(session\.session_id\);/);
  const shells = readFileSync(new URL('../src/ui/api/endpoints/shells.ts', import.meta.url), 'utf8');
  assert.match(shells, /killShell:[\s\S]*?terminalSessionRegistry\.closeSession\(sessionId\);[\s\S]*?restartShell:/);
});
