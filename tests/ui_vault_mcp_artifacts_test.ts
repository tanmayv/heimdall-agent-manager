import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mcpWorkerFixture } from './helpers/mcpWorkerFixture.ts';
import { mcpJobDigest, mcpJobScopeAllowed, transformMcpWorkerJob, verifyMcpWorkerJob } from '../src/ui/utils/mcpWorker.ts';
import { decryptVaultBytes, encryptVaultText } from '../src/ui/utils/vaultContent.ts';
import { encryptVaultBytes } from '../src/ui/utils/vaultCrypto.ts';

const scope = 'mcp:chains mcp:artifacts:read mcp:artifacts:write';
test('artifact workers seal only bounded typed prose with explicit artifact write consent', async () => {
  const f = await mcpWorkerFixture(Date.now(), scope);
  for (const [tool, input] of [
    ['artifacts.create', { name: 'Private result.md', description: '', content: '# Private result\nDone.' }],
    ['artifacts.update', { name: 'Renamed.md', description: '' }],
  ] as const) {
    const job = { ...f.job, tool, operation: 'seal_resource' as const, payload: JSON.stringify(input) };
    job.digest = await mcpJobDigest(job);
    await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
    const output = JSON.parse(await transformMcpWorkerJob(job, f.keyring));
    for (const [key, value] of Object.entries(input)) {
      assert.match(output[key], /^vault:v2:/);
      const opened = await decryptVaultBytes(output[key], f.keyring);
      assert.equal(opened.status, 'ok');
      if (opened.status === 'ok') { assert.equal(new TextDecoder().decode(opened.bytes), value); opened.bytes.fill(0); }
    }
    for (const fields of [{ path: '/etc/passwd' }, { content_base64: 'secret' }, { owner_user_id: 'foreign' }]) {
      await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify(fields) }, f.keyring));
    }
  }
  for (const content of ['x'.repeat(65537), 'é'.repeat(32769), '\0', '\ud800']) {
    await assert.rejects(transformMcpWorkerJob({ ...f.job, tool: 'artifacts.create', operation: 'seal_resource', payload: JSON.stringify({ content }) }, f.keyring));
  }
  // artifacts.update seals a new version's text (REQ-ART-P5), never a bundle or comment fields.
  for (const fields of [{ content_base64: 'UEsDBA==' }, { body: 'not an update field' }, { change_summary: 's'.repeat(16385) }]) {
    await assert.rejects(transformMcpWorkerJob({ ...f.job, tool: 'artifacts.update', operation: 'seal_resource', payload: JSON.stringify(fields) }, f.keyring));
  }
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:artifacts:read', 'artifacts.create', 'seal_resource'), false);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:tasks:write', 'artifacts.create', 'seal_resource'), false);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:artifacts:write', 'artifacts.get', 'read'), false);
  assert.equal(mcpJobScopeAllowed(scope, 'artifacts.delete', 'seal_resource'), false);
  assert.equal(mcpJobScopeAllowed(scope, 'artifacts.get', 'seal_resource'), false);
});

test('artifact reads decrypt native content and preserve task links without paths or foreign data', async () => {
  const f = await mcpWorkerFixture(Date.now(), scope);
  const token = JSON.parse(f.job.payload).chain.title;
  const record = { owner_user_id: f.job.owner, artifact_id: 'art_result', name: token, description: token, content: token, content_type: 'text/markdown', task_id: 'task_result', chain_id: 'chain_result', link: 'artifact://art_result', revision: 'a'.repeat(64), blob_ref: '/private/path', origin_ref: 'never expose', secret: 'never expose' };
  const job = { ...f.job, tool: 'artifacts.get', operation: 'read' as const, payload: JSON.stringify({ records_kind: 'artifact', records: [record] }) };
  job.digest = await mcpJobDigest(job);
  await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
  const result = JSON.parse(await transformMcpWorkerJob(job, f.keyring));
  assert.equal(result.records[0].content, 'worker secret title');
  assert.equal(result.records[0].link, 'artifact://art_result');
  assert.equal(result.records[0].task_id, 'task_result');
  assert.ok(!JSON.stringify(result).includes('/private/path') && !JSON.stringify(result).includes('never expose'));
  for (const owner_user_id of ['foreign', 'system']) {
    await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify({ records_kind: 'artifact', records: [{ ...record, owner_user_id, read_only: true }] }) }, f.keyring));
  }
  for (const content of ['x'.repeat(65537), '\0', await encryptVaultText('é'.repeat(32769), f.keyring)]) {
    await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify({ records_kind: 'artifact', records: [{ ...record, content }] }) }, f.keyring));
  }
  const metadata = JSON.parse(await transformMcpWorkerJob({ ...job, payload: JSON.stringify({ records_kind: 'artifact', records: [{ owner_user_id: f.job.owner, artifact_id: 'art_binary', content_error: 'unsupported_content_type', content_type: 'image/png' }] }) }, f.keyring));
  assert.equal(metadata.records[0].content_error, 'unsupported_content_type');
  assert.equal(metadata.records[0].content, undefined);
});

// REQ-ART-P5: new versions, comment writes and versions/threads reads mirror the
// Odin vault tables (CONTROL_SEAL_ARTIFACT_UPDATE / _COMMENT, artifact_version /
// artifact_thread / artifact_comment projections).
test('artifact version and comment workers seal and open only their prose', async () => {
  const f = await mcpWorkerFixture(Date.now(), scope);
  const sealed = async (tool: string, input: Record<string, string>) => {
    const job = { ...f.job, tool, operation: 'seal_resource' as const, payload: JSON.stringify(input) };
    job.digest = await mcpJobDigest(job);
    await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
    const output = JSON.parse(await transformMcpWorkerJob(job, f.keyring));
    for (const [key, value] of Object.entries(input)) {
      const opened = await decryptVaultBytes(output[key], f.keyring);
      assert.equal(opened.status, 'ok');
      if (opened.status === 'ok') { assert.equal(new TextDecoder().decode(opened.bytes), value); opened.bytes.fill(0); }
    }
  };
  await sealed('artifacts.update', { content: '# v2', change_summary: 'tighten the intro' });
  await sealed('artifacts.comments.create', { body: 'Please fix @inst_a', text_quote: 'quoted', prefix: 'pre', suffix: 'suf' });
  for (const fields of [{ body: 'x', name: 'not a comment field' }, { body: 'x', text_quote: '  ' }, { body: 'x', prefix: 'p'.repeat(8193) }, { body: 'b'.repeat(65537) }, { body: ' ' }]) {
    await assert.rejects(transformMcpWorkerJob({ ...f.job, tool: 'artifacts.comments.create', operation: 'seal_resource', payload: JSON.stringify(fields) }, f.keyring));
  }
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:artifacts:read', 'artifacts.versions', 'read'), true);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:artifacts:read', 'artifacts.comments.list', 'read'), true);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:artifacts:write', 'artifacts.comments.list', 'read'), false);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:artifacts:read', 'artifacts.comments.create', 'seal_resource'), false);
  assert.equal(mcpJobScopeAllowed('mcp:chains mcp:artifacts:write', 'artifacts.comments.create', 'seal_resource'), true);
  assert.equal(mcpJobScopeAllowed(scope, 'artifacts.comments.resolve', 'seal_resource'), false);

  const read = async (tool: string, records_kind: string, records: unknown[]) => {
    const job = { ...f.job, tool, operation: 'read' as const, payload: JSON.stringify({ records_kind, records }) };
    job.digest = await mcpJobDigest(job);
    await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
    return job;
  };
  const owner = f.job.owner;
  const summary = await encryptVaultText('tighten the intro', f.keyring);
  const versions = await read('artifacts.versions', 'artifact_version', [{ owner_user_id: owner, artifact_id: 'art_a', version_no: 2, change_summary: summary, author_kind: 'user', content: 'never projected' }]);
  const v = JSON.parse(await transformMcpWorkerJob(versions, f.keyring));
  assert.equal(v.records_kind, 'artifact_version');
  assert.equal(v.records[0].change_summary, 'tighten the intro');
  assert.equal(v.records[0].version_no, 2);
  assert.equal(v.records[0].content, undefined);
  const comment = { owner_user_id: owner, comment_id: 'acmt_1', body: await encryptVaultText('please fix', f.keyring), mentions: [{ kind: 'instance', id: 'inst_a' }] };
  const thread = { owner_user_id: owner, thread_id: 'ath_1', anchor_kind: 'text', anchor: { line_start: 3 }, text_quote: await encryptVaultText('the quote', f.keyring), comments: [comment] };
  const threads = await read('artifacts.comments.list', 'artifact_thread', [thread]);
  const out = JSON.parse(await transformMcpWorkerJob(threads, f.keyring));
  assert.equal(out.records[0].text_quote, 'the quote');
  assert.deepEqual(out.records[0].anchor, { line_start: 3 });
  assert.equal(out.records[0].comments[0].body, 'please fix');
  assert.deepEqual(out.records[0].comments[0].mentions, [{ kind: 'instance', id: 'inst_a' }]);
  assert.ok(!JSON.stringify(out).includes('vault:v2:'));
  for (const bad of [
    { ...thread, comments: [{ ...comment, owner_user_id: 'someone_else' }] },
    { ...thread, comments: [{ ...comment, mentions: ['inst_a'] }] },
    { ...thread, anchor: 'not an object' },
  ]) {
    await assert.rejects(transformMcpWorkerJob({ ...threads, payload: JSON.stringify({ records_kind: 'artifact_thread', records: [bad] }) }, f.keyring));
  }
  // The records kind must match the tool.
  await assert.rejects(transformMcpWorkerJob({ ...threads, payload: JSON.stringify({ records_kind: 'artifact', records: [thread] }) }, f.keyring));
});

// Hub-packed html-bundle (artifacts.create entry/files) relayed as content_base64.
const BUNDLE_B64 = 'UEsDBBQAAAAAAFW3Yl2UKFEnLwAAAC8AAAAWAAAAaGVpbWRhbGwtYXJ0aWZhY3QuanNvbnsiZm9ybWF0X3ZlcnNpb24iOjEsImVudHJ5cG9pbnQiOiJpbmRleC5odG1sIn0KUEsDBBQAAAAAAFW3Yl07wbBJIQAAACEAAAAKAAAAaW5kZXguaHRtbDwhZG9jdHlwZSBodG1sPjxpbWcgc3JjPWxvZ28ucG5nPlBLAwQUAAAAAABVt2JdVoDwEwcAAAAHAAAACAAAAGxvZ28ucG5niVBORwD/gFBLAQIUAxQAAAAAAFW3Yl2UKFEnLwAAAC8AAAAWAAAAAAAAAAAAAACAAQAAAABoZWltZGFsbC1hcnRpZmFjdC5qc29uUEsBAhQDFAAAAAAAVbdiXTvBsEkhAAAAIQAAAAoAAAAAAAAAAAAAAIABYwAAAGluZGV4Lmh0bWxQSwECFAMUAAAAAABVt2JdVoDwEwcAAAAHAAAACAAAAAAAAAAAAAAAgAGsAAAAbG9nby5wbmdQSwUGAAAAAAMAAwCyAAAA2QAAAAAA';
test('artifact workers re-validate and seal a relayed html-bundle byte-exact', async () => {
  const f = await mcpWorkerFixture(Date.now(), scope);
  const job = { ...f.job, tool: 'artifacts.create', operation: 'seal_resource' as const, payload: JSON.stringify({ name: 'Site', content_base64: BUNDLE_B64 }) };
  job.digest = await mcpJobDigest(job);
  await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
  const output = JSON.parse(await transformMcpWorkerJob(job, f.keyring));
  const opened = await decryptVaultBytes(output.content_base64, f.keyring);
  assert.equal(opened.status, 'ok');
  if (opened.status === 'ok') assert.equal(Buffer.from(opened.bytes).toString('base64'), BUNDLE_B64);
  const notBundle = Buffer.from([1, 2, 3, 4]).toString('base64');
  for (const fields of [{ name: 'x', content_base64: notBundle }, { name: 'x', content_base64: 'eB==' }, { name: 'x', content_base64: `${BUNDLE_B64}\n` }, { name: 'x', content_base64: BUNDLE_B64, content: 'x' }]) {
    await assert.rejects(transformMcpWorkerJob({ ...job, payload: JSON.stringify(fields) }, f.keyring));
  }
  await assert.rejects(transformMcpWorkerJob({ ...job, tool: 'artifacts.update', payload: JSON.stringify({ content_base64: BUNDLE_B64 }) }, f.keyring));
  // The raised payload bound is artifact-create only.
  const big = { ...f.job, tool: 'memories.create', operation: 'seal_resource' as const, payload: 'x'.repeat(4 * 1024 * 1024 + 1) };
  big.digest = await mcpJobDigest(big);
  await assert.rejects(verifyMcpWorkerJob(big, f.identity, f.chain, big.resource, f.now));
});

test('artifact workers open a relayed html-bundle download byte-exact (>4 MiB job)', async () => {
  const f = await mcpWorkerFixture(Date.now(), scope);
  const record = { owner_user_id: f.job.owner, artifact_id: 'art_site', name: await encryptVaultText('Site', f.keyring), kind: 'html-bundle', content_type: 'application/zip', mime: 'application/zip', ext: 'zip', content_base64: await encryptVaultBytes(Buffer.from(BUNDLE_B64, 'base64'), f.keyring) };
  const job = { ...f.job, tool: 'artifacts.get', operation: 'read' as const, payload: JSON.stringify({ records_kind: 'artifact', records: [record] }) };
  job.digest = await mcpJobDigest(job);
  await verifyMcpWorkerJob(job, f.identity, f.chain, job.resource, f.now);
  const result = JSON.parse(await transformMcpWorkerJob(job, f.keyring));
  assert.equal(result.records[0].content_base64, BUNDLE_B64);
  assert.equal(result.records[0].name, 'Site');
  assert.ok(!JSON.stringify(result).includes('vault:v2:'));
  // Non-bundle kinds, text+bundle mixes, list tools and non-ZIP plaintext are refused.
  const notZip = await encryptVaultBytes(new Uint8Array([1, 2, 3, 4, 5]), f.keyring);
  for (const [tool, row] of [['artifacts.get', { ...record, kind: 'markdown' }], ['artifacts.get', { ...record, content: 'x' }], ['artifacts.list', record], ['artifacts.get', { ...record, content_base64: notZip }], ['artifacts.get', { ...record, content_base64: BUNDLE_B64 }]] as const) {
    await assert.rejects(transformMcpWorkerJob({ ...job, tool, payload: JSON.stringify({ records_kind: 'artifact', records: [row] }) }, f.keyring));
  }
  // Download jobs may exceed 4 MiB (15 MiB archive budget); other reads may not.
  const large = { ...job, payload: JSON.stringify({ records_kind: 'artifact', records: [record], pad: 'x'.repeat(5 * 1024 * 1024) }) };
  large.digest = await mcpJobDigest(large);
  await verifyMcpWorkerJob(large, f.identity, f.chain, large.resource, f.now);
  const other = { ...large, tool: 'memories.get' };
  other.digest = await mcpJobDigest(other);
  await assert.rejects(verifyMcpWorkerJob(other, f.identity, f.chain, other.resource, f.now));
});

test('artifact text may mention the bare vault prefix but never carries a complete token', async () => {
  const f = await mcpWorkerFixture(Date.now(), scope);
  const read = async (content: string) => JSON.parse(await transformMcpWorkerJob({ ...f.job, tool: 'artifacts.get', payload: JSON.stringify({ records_kind: 'artifact', records: [{ owner_user_id: f.job.owner, artifact_id: 'art_a', content_type: 'text/markdown', content }] }) }, f.keyring)).records[0].content;
  for (const prose of ['names show as vault:v2: here', 'names show as `vault:v2:...`', 'vault:v2:<vault_id>:e<epoch>:<b64>']) {
    assert.equal(await read(await encryptVaultText(prose, f.keyring)), prose);
  }
  const token = await encryptVaultText('never expose', f.keyring);
  for (const bad of [await encryptVaultText(token, f.keyring), token.slice(0, -8), 'vault:v2:broken']) await assert.rejects(read(bad));
});
