import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { fileURLToPath } from 'node:url';
import { executionModeBadge, normalizeSandboxEvents, sandboxEventLabel } from '../src/ui/api/sandboxEvents.ts';

test('host mode is always badged as full machine access; sandbox when chain or project says so', () => {
  assert.equal(executionModeBadge('', 'host').label, 'Full machine access');
  assert.equal(executionModeBadge(undefined, undefined).kind, 'host');
  assert.equal(executionModeBadge('', 'sandbox').kind, 'sandbox');
  assert.equal(executionModeBadge('host', 'sandbox').kind, 'host', 'an explicit chain mode wins');
  assert.equal(executionModeBadge('sandbox', 'host').label, 'Sandboxed');
});

test('sandbox events normalize and never surface a plaintext detail', () => {
  const events = normalizeSandboxEvents([
    { id: 2, kind: 'egress_deny', decision: 'deny', detail: 'vault:v2:e1:abc', count: 3, ts_ms: 1000, bridge_id: 'b' },
    { id: 1, kind: 'egress_deny', detail: 'evil.example.com', ts_ms: 900 },
  ]);
  assert.equal(events.length, 2);
  assert.equal(events[0].detail, 'vault:v2:e1:abc');
  assert.equal(events[0].count, 3);
  assert.equal(events[1].detail, '', 'plaintext detail dropped');
  assert.equal(events[1].count, 1);
  assert.deepEqual(normalizeSandboxEvents(null), []);
});

test('event kinds have human labels and tones', () => {
  assert.deepEqual(sandboxEventLabel('egress_deny'), { label: 'Network blocked', tone: 'warning' });
  assert.equal(sandboxEventLabel('launch_failed').tone, 'danger');
  assert.equal(sandboxEventLabel('something_new').label, 'something_new');
});

const root = fileURLToPath(new URL('..', import.meta.url));
const read = (p: string) => fs.readFileSync(`${root}/${p}`, 'utf8');

test('the chat header renders the execution badge and the instance pane the timeline', () => {
  assert.match(read('src/ui/components/workbench/AgentChatPane.tsx'), /conversation-thread-execution-pill/);
  assert.match(read('src/ui/components/agents/AgentDetail.tsx'), /<SandboxTimeline instanceId=\{instanceId\} \/>/);
  assert.match(read('src/ui/api/endpoints/agents.ts'), /\/sandbox-events/);
});
