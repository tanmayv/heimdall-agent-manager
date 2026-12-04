import { test } from 'node:test';
import assert from 'node:assert/strict';
import { keyringFromHex } from './helpers/vaultTestKeyring.ts';
import { installFetchCapture, installWindowShim } from './helpers/vaultEndpointHarness.ts';
import { openKnowledgeTopic, writeKnowledgeTopic, type KnowledgeTopic } from '../src/ui/api/endpoints/knowledgeTopics.ts';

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
    await writeKnowledgeTopic({ action: 'create', topic, scopeCount: 3 }, key);
    assert.equal(captured.requests.length, 1);
    const req = captured.requests[0];
    const body = typeof req.body === 'string' ? JSON.parse(req.body) : req.body;
    const write = body.write;
    assert.equal(write.project_id, 'proj_example');
    assert.equal(write.template_id, 'tmpl_worker');
    assert.equal(write.scope_count, 3);
    for (const phrase of ['Private deployment', 'private-deployment', 'Promote the canary', 'abcd1234', 'last_verified', 'pinned']) {
      assert.ok(!JSON.stringify(body).includes(phrase));
    }
    const opened = await openKnowledgeTopic({ ...topic, header: write.header, sections: write.sections }, key);
    assert.equal(opened.header.title, topic.header.title);
    assert.equal(opened.header.pinned, true);
    assert.equal(opened.header.last_updated, '2026-12-04T00:00:00Z');
    assert.deepEqual(opened.sections, topic.sections);
    const damaged = await openKnowledgeTopic({ ...topic, header: write.header, sections: [...write.sections, write.header] }, key);
    assert.equal(damaged.unreadableSections, 1);
    assert.deepEqual(damaged.sections, topic.sections);
  } finally {
    globalThis.fetch = originalFetch;
  }
});
