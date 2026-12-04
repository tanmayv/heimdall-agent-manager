import { test } from 'node:test';
import assert from 'node:assert/strict';
import { keyringFromHex } from './helpers/vaultTestKeyring.ts';
import { installFetchCapture, installWindowShim } from './helpers/vaultEndpointHarness.ts';
import { knowledgeKeyTag, listKnowledgeTopics, openKnowledgeTopic, writeKnowledgeTopic, type KnowledgeTopic } from '../src/ui/api/endpoints/knowledgeTopics.ts';

const key = await keyringFromHex('0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef');
const topic: KnowledgeTopic = {
  topic_id: '', project_id: 'proj_example', template_id: 'tmpl_worker', revision: 0,
  header: { key: 'private-deployment', title: 'Private deployment?', pinned: true, last_updated: '2026-12-03T00:00:00Z', last_verified: '' },
  sections: [{
    title: 'Rollout', last_updated: '2026-12-04T00:00:00Z',
    claims: [{ text: 'Promote the canary', sources: [{ kind: 'commit', id: 'abcd1234' }] }],
  }],
};

test('Knowledge writes keep routing visible and seal every header and claim field before fetch', async () => {
  installWindowShim();
  const originalFetch = globalThis.fetch;
  const captured = installFetchCapture();
  try {
    await writeKnowledgeTopic({ action: 'create', topic,  }, key);
    assert.equal(captured.requests.length, 1);
    const req = captured.requests[0];
    const body = typeof req.body === 'string' ? JSON.parse(req.body) : req.body;
    const write = body.write;
    assert.equal(write.project_id, 'proj_example');
    assert.equal(write.template_id, 'tmpl_worker');
    assert.match(write.key_tag, /^[a-f0-9]{64}$/);
    for (const phrase of ['Private deployment', 'private-deployment', 'Promote the canary', 'abcd1234', 'last_verified', 'pinned']) {
      assert.ok(!JSON.stringify(body).includes(phrase));
    }
    const opened = await openKnowledgeTopic({ ...topic, header: write.header, sealed_key: write.sealed_key, sections: write.sections }, key);
    assert.equal(opened.header.title, topic.header.title);
    assert.equal(opened.header.pinned, true);
    assert.equal(opened.header.last_updated, topic.header.last_updated);
    assert.deepEqual(opened.sections, topic.sections);
    const damaged = await openKnowledgeTopic({ ...topic, header: write.header, sealed_key: write.sealed_key, sections: [...write.sections, write.header] }, key);
    assert.equal(damaged.unreadableSections, 1);
    assert.deepEqual(damaged.sections, topic.sections);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test('Topic key tags match the native vector and stay private', async () => {
  const fixture = await keyringFromHex('39' + '00'.repeat(31), 'fixture');
  assert.equal(await knowledgeKeyTag('same', 'proj_fixture', 'tmpl_worker', fixture), 'a8abf5f5942b974474798ccf80c451d92c6915c35c4ab0381ae12971ec3bca2b');
});

test('An unreadable header does not hide healthy topics or stop pagination', async () => {
  installWindowShim();
  const oldFetch = globalThis.fetch;
  const capture = installFetchCapture();
  try {
    await writeKnowledgeTopic({ action: 'create', topic }, key);
    const { header, sealed_key } = capture.requests[0].body.write;
    let calls = 0;
    globalThis.fetch = (async () => {
      calls++;
      return new Response(JSON.stringify({ data: { next_id: calls === 1 ? 'ktop_first' : '', topics: [{
        topic_id: calls === 1 ? 'ktop_first' : 'ktop_second', revision: 1, project_id: 'proj_example',
        template_id: '', header: calls === 1 ? 'vault:v2:unreadable' : header, sealed_key,
      }] } }), { status: 200 });
    }) as typeof fetch;
    const result = await listKnowledgeTopics('proj_example', key);
    assert.equal(calls, 2);
    assert.deepEqual(result.map((r) => [r.topic_id, r.locked ?? false]), [['ktop_first', true], ['ktop_second', false]]);
    assert.equal(result[1].header.title, topic.header.title);
  } finally {
    globalThis.fetch = oldFetch;
  }
});
