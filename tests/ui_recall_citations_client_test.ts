import test from 'node:test';
import assert from 'node:assert/strict';

// REQ-CITE-4: recall citation reads ride the Hub-blind task-chain search envelope.
// The Hub-facing wire carries only routing fields and ciphertext.

test('recall citations: sealed op request, cursor and scope, opened response', async () => {
  const { deriveTaskChainSearchKey, setActiveTaskChainSearchKey } = await import('../src/ui/utils/taskChainSearchKey.ts');
  const { fetchRecallCitationsEncrypted, openTaskChainSearch, sealTaskChainSearch, taskChainSearchAad } = await import('../src/ui/utils/taskChainSearch.ts');
  const key = await deriveTaskChainSearchKey('61'.repeat(32), 1);
  setActiveTaskChainSearchKey(key);
  const owner = 'user-recall-1';
  const originalFetch = globalThis.fetch;
  const seen: any[] = [];
  let mismatch = false;
  globalThis.fetch = (async (url: string, init: any) => {
    assert.ok(String(url).endsWith('/task-chains/search/relay'));
    const wire = JSON.parse(init.body);
    assert.deepEqual(Object.keys(wire).sort(), ['bridge_id', 'envelope', 'expires_at_ms', 'request_id']);
    assert.equal(init.body.includes('chat_c1') || init.body.includes('task_t1'), false, 'scope ids never reach the Hub in clear');
    const aad = (direction: 'request' | 'response') => taskChainSearchAad(owner, wire.bridge_id, wire.request_id, direction, wire.expires_at_ms, 1);
    const plain = await openTaskChainSearch<any>(wire.envelope, key, aad('request'));
    seen.push(plain);
    const envelope = await sealTaskChainSearch({
      op: 'recall_citations', request_id: mismatch ? 'other' : wire.request_id, bridge_id: wire.bridge_id,
      titles_available: true, next_after: 7, has_more: false,
      rows: [{ seq: 7, at_ms: 1, kind: 'shown', self_found: false, surface: 'message', subject_id: 'msg_1',
        conversation_id: 'chat_c1', task_id: '', item_id: 'task_0123456789abcdef', title: 'Deploy the Hub' }],
    }, key, aad('response'));
    return new Response(JSON.stringify({ data: { ok: true, envelope } }), { status: 200, headers: { 'Content-Type': 'application/json' } });
  }) as typeof fetch;
  try {
    const first = await fetchRecallCitationsEncrypted('bridge-a', owner, { conversationId: 'chat_c1' }, 5, 50);
    assert.equal(seen[0].op, 'recall_citations');
    assert.equal(seen[0].conversation_id, 'chat_c1');
    assert.equal(seen[0].task_id, undefined);
    assert.equal(seen[0].after, 5);
    assert.equal(seen[0].limit, 50);
    assert.equal(first.next_after, 7);
    assert.equal(first.rows[0].title, 'Deploy the Hub');

    await fetchRecallCitationsEncrypted('bridge-a', owner, { taskId: 'task_t1' });
    assert.equal(seen[1].task_id, 'task_t1');
    assert.equal(seen[1].after, 0);

    mismatch = true;
    await assert.rejects(fetchRecallCitationsEncrypted('bridge-a', owner, { taskId: 'task_t1' }), (e: any) => e.code === 'invalid_envelope');
    await assert.rejects(fetchRecallCitationsEncrypted('', owner, { taskId: 'task_t1' }), (e: any) => e.code === 'bridge_offline');
    await assert.rejects(fetchRecallCitationsEncrypted('bridge-a', owner, { taskId: 'task_t1' }, 0, 201), (e: any) => e.code === 'limit_exceeded');
  } finally {
    globalThis.fetch = originalFetch;
    setActiveTaskChainSearchKey(null);
  }
});
