import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mcpWorkerFixture } from './helpers/mcpWorkerFixture.ts';
import { mcpJobDigest, mcpJobScopeAllowed, transformMcpWorkerJob, verifyMcpWorkerJob } from '../src/ui/utils/mcpWorker.ts';
import { decryptVaultBytes } from '../src/ui/utils/vaultContent.ts';
import { mcpScopeLabels } from '../src/ui/utils/mcpCapabilities.ts';

// External agents (docs/plans/external-agents.md 6.3): the browser worker seals
// only an external instance's label and conversation link, and only under mcp:claims.
const scope = 'mcp:chains mcp:instances:read mcp:claims';
test('external instance label and link are sealed only under mcp:claims', async () => {
  const f = await mcpWorkerFixture(Date.now(), scope);
  for (const tool of ['instances.attach_external', 'instances.update_external']) {
    const fields = { label: 'Cloud session', conversation_url: 'https://claude.ai/code/session_a' };
    const job = { ...f.job, operation: 'seal_resource' as const, tool, payload: JSON.stringify(fields) };
    job.digest = await mcpJobDigest(job);
    await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
    const result = JSON.parse(await transformMcpWorkerJob(job, f.keyring));
    for (const [key, text] of Object.entries(fields)) {
      assert.match(result[key], /^vault:v2:/);
      const opened = await decryptVaultBytes(result[key], f.keyring);
      assert.equal(opened.status, 'ok');
      if (opened.status === 'ok') { assert.equal(new TextDecoder().decode(opened.bytes), text); opened.bytes.fill(0); }
    }
    // Only label and conversation_url; nothing empty or oversized.
    await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify({ kind: 'claude_cloud' }) }, f.keyring));
    await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify({ label: '   ' }) }, f.keyring));
    await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify({ label: 'x'.repeat(201) }) }, f.keyring));
  }
  assert.equal(mcpJobScopeAllowed(scope, 'instances.attach_external', 'seal_resource'), true);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:instances:read mcp:instances:control', 'instances.attach_external', 'seal_resource'), false);
  assert.equal(mcpJobScopeAllowed(scope, 'instances.detach_external', 'seal_resource'), false);
  assert.equal(mcpJobScopeAllowed(scope, 'instances.attach_external', 'seal_task'), false);
});

test('the consent page names the external agent capability', () => {
  const labels = mcpScopeLabels('mcp:chains mcp:claims');
  assert.ok(labels.some(label => /external agent/i.test(label)), labels.join(' | '));
});
