import test from 'node:test';
import assert from 'node:assert/strict';

// Palette recall: when the palette aborts a recall (superseded, Recall tab left,
// palette closed), the bridge is told to skip it if it is still queued. The cancel
// carries only the outer correlation, never the query.

test('aborting a palette recall sends one cancel per unanswered bridge', async () => {
  const { deriveTaskChainSearchKey, setActiveTaskChainSearchKey } = await import('../src/ui/utils/taskChainSearchKey.ts');
  const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
  setActiveTaskChainSearchKey(await deriveTaskChainSearchKey('71'.repeat(32), 1));
  const originalFetch = globalThis.fetch;
  const relays: any[] = [];
  const cancels: any[] = [];
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = String(input?.url ?? input);
    if (url.endsWith('/bridges')) {
      return new Response(JSON.stringify({ bridges: [{ bridge_id: 'bridge-a', status: 'online', runtime_connected: true, vault_status: 'unlocked', task_chain_search_ready: true }] }), { status: 200, headers: { 'Content-Type': 'application/json' } });
    }
    if (url.endsWith('/task-chains/search/relay/cancel')) {
      cancels.push({ body: JSON.parse(init.body), keepalive: init.keepalive, credentials: init.credentials });
      return new Response('{"data":{"sent":true}}', { status: 200 });
    }
    if (url.endsWith('/task-chains/search/relay')) {
      relays.push(JSON.parse(init.body));
      return new Promise((_, reject) => init.signal?.addEventListener('abort', () => reject(new DOMException('aborted', 'AbortError'))));
    }
    throw new Error(`unexpected fetch ${url}`);
  }) as typeof fetch;
  try {
    const controller = new AbortController();
    const pending = recallEncrypted('dead ends in auth', 'owner-1', { limit: 10, signal: controller.signal });
    for (let i = 0; i < 50 && relays.length === 0; i += 1) await new Promise((r) => setTimeout(r, 5));
    assert.equal(relays.length, 1, 'one relay, no hedge to a second bridge');
    controller.abort();
    await assert.rejects(pending);
    assert.equal(cancels.length, 1);
    assert.deepEqual(cancels[0].body, { bridge_id: 'bridge-a', request_id: relays[0].request_id });
    assert.equal(cancels[0].credentials, 'include');
    assert.equal(cancels[0].keepalive, true, 'survives the palette closing');
    assert.equal(JSON.stringify(cancels[0].body).includes('dead ends'), false, 'the query never reaches the Hub in clear');
  } finally {
    globalThis.fetch = originalFetch;
    setActiveTaskChainSearchKey(null);
  }
});
