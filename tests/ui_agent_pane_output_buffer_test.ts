// REQ-MEM-UI-1: the agent pane held every PTY chunk for the life of the pane (it was only
// replayed once, when xterm mounted), so a busy agent grew the tab's heap without bound.
// The buffer now covers only the window before mount, byte-capped, and is drained on mount.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import {
  AGENT_PANE_PREMOUNT_BUFFER_MAX_BYTES,
  createAgentPaneOutputBuffer,
  drainAgentPaneOutput,
  holdAgentPaneOutput,
  resetAgentPaneOutputBuffer,
} from '../src/ui/components/chat/agentPaneOutputBuffer.ts';

const heldBytes = (chunks: Array<Uint8Array | string>) => chunks.reduce((n, c) => n + c.length, 0);

test('pre-mount buffer stays at or below the cap after many chunks, dropping the oldest', () => {
  const buffer = createAgentPaneOutputBuffer();
  const chunk = new Uint8Array(4096).fill(0x61);
  for (let i = 0; i < 2000; i++) holdAgentPaneOutput(buffer, chunk); // ~8 MB offered
  assert.ok(buffer.bytes <= AGENT_PANE_PREMOUNT_BUFFER_MAX_BYTES, `held ${buffer.bytes} bytes`);
  assert.equal(buffer.bytes, heldBytes(buffer.chunks));
  assert.equal(buffer.hasOutput, true);

  const marked = createAgentPaneOutputBuffer();
  for (let i = 0; i < 400; i++) holdAgentPaneOutput(marked, `chunk-${String(i).padStart(4, '0')}`, 100);
  assert.ok(marked.bytes <= 100);
  assert.equal(marked.chunks[marked.chunks.length - 1], 'chunk-0399', 'the newest chunk is kept');
  assert.ok(!marked.chunks.includes('chunk-0000'), 'the oldest chunk was dropped');
});

test('a single chunk larger than the cap keeps its tail', () => {
  const buffer = createAgentPaneOutputBuffer();
  holdAgentPaneOutput(buffer, 'abcdefghij', 4);
  assert.deepEqual(buffer.chunks, ['ghij']);
  assert.equal(buffer.bytes, 4);
});

test('draining on mount leaves zero bytes held but remembers that output arrived', () => {
  const buffer = createAgentPaneOutputBuffer();
  holdAgentPaneOutput(buffer, 'hello ');
  holdAgentPaneOutput(buffer, new Uint8Array([0x77, 0x6f]));
  holdAgentPaneOutput(buffer, '');
  const replay = drainAgentPaneOutput(buffer);
  assert.equal(replay.length, 2);
  assert.equal(buffer.chunks.length, 0);
  assert.equal(buffer.bytes, 0);
  assert.equal(buffer.hasOutput, true, 'the empty-state checks still see output');
  resetAgentPaneOutputBuffer(buffer);
  assert.equal(buffer.hasOutput, false);
});

test('the pane buffers only before xterm exists and drains on mount', () => {
  const source = readFileSync(new URL('../src/ui/components/chat/AgentPaneComposerPanel.tsx', import.meta.url), 'utf8');
  assert.match(source, /if \(term\) \{\s*streamBufferRef\.current\.hasOutput = true;\s*\} else \{\s*holdAgentPaneOutput\(streamBufferRef\.current, bytes\);/);
  assert.match(source, /drainAgentPaneOutput\(streamBufferRef\.current\)/);
  assert.doesNotMatch(source, /streamBufferRef\.current\.push\(/);
  assert.doesNotMatch(source, /streamBufferRef\.current\.length === 0/);
});
