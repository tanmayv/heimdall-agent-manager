import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mcpWorkerFixture } from './helpers/mcpWorkerFixture.ts';
import { mcpJobDigest, mcpJobScopeAllowed, transformMcpWorkerJob, verifyMcpWorkerJob } from '../src/ui/utils/mcpWorker.ts';
import { decryptVaultBytes, encryptVaultText } from '../src/ui/utils/vaultContent.ts';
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

// inbox.read opens only message bodies; inbox.send seals one body; both under mcp:claims.
test('an external agent inbox is opened and written only under mcp:claims', async () => {
  const f = await mcpWorkerFixture(Date.now(), scope);
  const sealed = await encryptVaultText('Please rebase on main', f.keyring);
  const record = { owner_user_id: f.job.owner, message_id: 'msg_a', conversation_id: 'conv_a', direction: 'user_to_agent', sender_agent_instance_id: 'inst_a', body: sealed, message_type: 'text', options: ['Red', 'Blue'], created_at: '2026-12-19T00:00:00Z', read_at: '' };
  const read = { ...f.job, operation: 'read' as const, tool: 'inbox.read', payload: JSON.stringify({ records_kind: 'inbox_message', records: [record] }) };
  read.digest = await mcpJobDigest(read);
  await verifyMcpWorkerJob(read, f.identity, f.chain, read.resource, f.now);
  const out = JSON.parse(await transformMcpWorkerJob(read, f.keyring));
  assert.equal(out.records_kind, 'inbox_message');
  assert.equal(out.records[0].body, 'Please rebase on main');
  assert.deepEqual(out.records[0].options, ['Red', 'Blue']);
  assert.equal(out.records[0].owner_user_id, undefined);
  // Another kind under the inbox tool is refused.
  await assert.rejects(transformMcpWorkerJob({ ...read, payload: JSON.stringify({ records_kind: 'instance', records: [] }) }, f.keyring));

  const send = { ...f.job, operation: 'seal_message' as const, tool: 'inbox.send', payload: JSON.stringify({ body: 'Rebased' }) };
  send.digest = await mcpJobDigest(send);
  const body = JSON.parse(await transformMcpWorkerJob(send, f.keyring)).body;
  assert.match(body, /^vault:v2:/);

  assert.equal(mcpJobScopeAllowed(scope, 'inbox.read', 'read'), true);
  assert.equal(mcpJobScopeAllowed(scope, 'inbox.send', 'seal_message'), true);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:chains:message', 'inbox.send', 'seal_message'), false);
  assert.equal(mcpJobScopeAllowed(scope, 'inbox.send', 'seal_comment'), false);
  assert.equal(mcpJobScopeAllowed(scope, 'inbox.read', 'seal_message'), false);
});

// work.start and work.finish: the record's text is sealed; ids and outcome never reach the worker.
test('an external agent work record is sealed only with both mcp:claims and mcp:tasks:write', async () => {
  const both = 'mcp:chains mcp:tasks:write mcp:claims';
  const f = await mcpWorkerFixture(Date.now(), both);
  const cases: Record<string, Record<string, string>> = {
    'work.start': { title: 'Pricing research', goal: 'Compare three vendors', label: 'ChatGPT: pricing', conversation_url: 'https://chatgpt.com/c/a' },
    'work.finish': { summary: 'Outcome: done.' + ' x'.repeat(8000) },
  };
  for (const [tool, fields] of Object.entries(cases)) {
    const job = { ...f.job, operation: 'seal_resource' as const, tool, payload: JSON.stringify(fields) };
    job.digest = await mcpJobDigest(job);
    await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
    const result = JSON.parse(await transformMcpWorkerJob(job, f.keyring));
    assert.deepEqual(Object.keys(result).sort(), Object.keys(fields).sort());
    for (const value of Object.values(result)) assert.match(String(value), /^vault:v2:/);
    await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify({ outcome: 'done' }) }, f.keyring));
    for (const key of Object.keys(fields)) await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify({ [key]: '  ' }) }, f.keyring), key);
    assert.equal(mcpJobScopeAllowed(both, tool, 'seal_resource'), true);
    assert.equal(mcpJobScopeAllowed(scope, tool, 'seal_resource'), false);
    assert.equal(mcpJobScopeAllowed('mcp:chains mcp:tasks:write', tool, 'seal_resource'), false);
    assert.equal(mcpJobScopeAllowed(both, tool, 'seal_task'), false);
  }
  await assert.rejects(transformMcpWorkerJob({ ...f.job, operation: 'seal_resource' as const, tool: 'work.start', payload: JSON.stringify({ label: 'x'.repeat(201) }) }, f.keyring));
});

// work.pending (12.7 R3): opens the task and chain titles and the holding
// session's label and link, under mcp:tasks:read only.
test('work waiting for an external agent is opened under mcp:tasks:read', async () => {
  const read = 'mcp:chains mcp:tasks:read';
  const f = await mcpWorkerFixture(Date.now(), read);
  const record = {
    owner_user_id: f.job.owner, task_id: 'task_a', chain_id: 'chain_a', chain_title: await encryptVaultText('Pricing', f.keyring), project_id: '',
    title: await encryptVaultText('Research prices', f.keyring), state: 'ready', status: 'changes_requested', assignee_agent_id: 'agt_a',
    holder_agent_instance_id: 'inst_a', holder_label: await encryptVaultText('ChatGPT: pricing', f.keyring),
    holder_conversation_url: await encryptVaultText('https://chatgpt.com/c/a', f.keyring), holder_last_seen_at: '2026-12-24T00:05:00Z',
    rework: true, attempt_no: 1, requirements_revision: 2, updated_at: '2026-12-24T00:00:00Z',
  };
  const job = { ...f.job, operation: 'read' as const, tool: 'work.pending', payload: JSON.stringify({ records_kind: 'pending_work', records: [record] }) };
  job.digest = await mcpJobDigest(job);
  await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
  const out = JSON.parse(await transformMcpWorkerJob(job, f.keyring));
  assert.equal(out.records_kind, 'pending_work');
  assert.equal(out.records[0].title, 'Research prices');
  assert.equal(out.records[0].chain_title, 'Pricing');
  assert.equal(out.records[0].holder_label, 'ChatGPT: pricing');
  assert.equal(out.records[0].holder_conversation_url, 'https://chatgpt.com/c/a');
  assert.equal(out.records[0].status, 'changes_requested');
  assert.equal(out.records[0].rework, true);
  // N6: the holder's last call passes through as plain text, for overlapping runs.
  assert.equal(out.records[0].holder_last_seen_at, '2026-12-24T00:05:00Z');
  await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify({ records_kind: 'inbox_message', records: [] }) }, f.keyring));
  assert.equal(mcpJobScopeAllowed(read, 'work.pending', 'read'), true);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:claims', 'work.pending', 'read'), false);
  assert.equal(mcpJobScopeAllowed(read, 'work.pending', 'seal_resource'), false);
  // recall.search is answered only by a bridge, which holds the index (vault/control_recall.odin).
  assert.equal(mcpJobScopeAllowed(read, 'recall.search', 'recall'), false);
});

// messages.read and topics.read open chats and topics only under their own consents.
test('chats and knowledge topics are opened only under mcp:messages:read and mcp:topics:open', async () => {
  const both = 'mcp:chains mcp:messages:read mcp:topics:open';
  const f = await mcpWorkerFixture(Date.now(), both);
  const run = async (tool: string, records_kind: string, record: Record<string, unknown>) => {
    const job = { ...f.job, operation: 'read' as const, tool, payload: JSON.stringify({ records_kind, records: [{ owner_user_id: f.job.owner, ...record }] }) };
    job.digest = await mcpJobDigest(job);
    await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
    return JSON.parse(await transformMcpWorkerJob(job, f.keyring)).records[0];
  };
  const message = await run('messages.read', 'inbox_message', { message_id: 'msg_a', conversation_id: 'chat_a', direction: 'user_to_agent', body: await encryptVaultText('Reject it', f.keyring) });
  assert.equal(message.body, 'Reject it');
  const topic = await run('topics.read', 'topic', { topic_id: 'ktop_a', project_id: '', revision: 3, header: await encryptVaultText('{"title":"Deploy?"}', f.keyring), sections: [await encryptVaultText('{"title":"Rollout"}', f.keyring)] });
  assert.deepEqual(topic, { topic_id: 'ktop_a', project_id: '', revision: 3, header: '{"title":"Deploy?"}', sections: ['{"title":"Rollout"}'] });
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:claims', 'messages.read', 'read'), false);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:topics:read', 'topics.read', 'read'), false);
});
