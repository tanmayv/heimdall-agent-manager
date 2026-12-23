import test from 'node:test';
import assert from 'node:assert/strict';

// P-cloud4 RC3 (REQ-CLD-19/20): palette recall with no online search Bridge wakes the
// owner's cloud bridge through POST /remote-bridge/wake (the hub's admission and default
// retry, never clearing a hold), says it is waking, and retries once the bridge is online.
// A recent wake is not repeated by type-ahead; a held or absent cloud bridge is not waited for.

const READY = { bridge_id: 'brg-cloud', status: 'online', runtime_connected: true, vault_status: 'unlocked', task_chain_search_ready: true };

type Mock = { online: boolean; wake: { status: number; body: string }; wakes: number; relays: any[]; bridgeReads: number };

async function withMock(mock: Mock, run: () => Promise<void>) {
  const { deriveTaskChainSearchKey, setActiveTaskChainSearchKey } = await import('../src/ui/utils/taskChainSearchKey.ts');
  const { resetRecallWakeForTests } = await import('../src/ui/utils/taskChainSearch.ts');
  setActiveTaskChainSearchKey(await deriveTaskChainSearchKey('71'.repeat(32), 1));
  resetRecallWakeForTests();
  const originalFetch = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = String(input?.url ?? input);
    if (url.endsWith('/bridges')) {
      mock.bridgeReads += 1;
      return new Response(JSON.stringify({ bridges: mock.online ? [READY] : [{ ...READY, status: 'offline', runtime_connected: false }] }), { status: 200, headers: { 'Content-Type': 'application/json' } });
    }
    if (url.endsWith('/remote-bridge/wake')) {
      mock.wakes += 1;
      return new Response(mock.wake.body, { status: mock.wake.status, headers: { 'Content-Type': 'application/json' } });
    }
    if (url.endsWith('/task-chains/search/relay/cancel')) return new Response('{"data":{"sent":true}}', { status: 200 });
    if (url.endsWith('/task-chains/search/relay')) {
      mock.relays.push(JSON.parse(init.body));
      return new Promise((_, reject) => init.signal?.addEventListener('abort', () => reject(new DOMException('aborted', 'AbortError'))));
    }
    throw new Error(`unexpected fetch ${url}`);
  }) as typeof fetch;
  try {
    await run();
  } finally {
    globalThis.fetch = originalFetch;
    setActiveTaskChainSearchKey(null);
    resetRecallWakeForTests();
  }
}

const waitFor = async (cond: () => boolean, ms = 6000) => {
  const end = Date.now() + ms;
  while (!cond() && Date.now() < end) await new Promise((r) => setTimeout(r, 20));
};

test('a sleeping cloud bridge is woken once, reported as waking, then asked', async () => {
  const mock: Mock = { online: false, wake: { status: 200, body: '{"data":{"status":"starting","failure":""}}' }, wakes: 0, relays: [], bridgeReads: 0 };
  await withMock(mock, async () => {
    const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
    let waking = 0;
    const controller = new AbortController();
    const pending = recallEncrypted('dead ends in auth', 'owner-1', { limit: 10, signal: controller.signal, onWaking: () => { waking += 1; } });
    await waitFor(() => waking > 0);
    assert.equal(mock.wakes, 1, 'one wake request');
    assert.equal(waking, 1, 'the palette is told it is waking');
    assert.equal(mock.relays.length, 0, 'nothing is relayed while it sleeps');
    mock.online = true;
    await waitFor(() => mock.relays.length > 0);
    assert.equal(mock.relays.length, 1, 'asked once it is online');
    assert.equal(mock.relays[0].bridge_id, 'brg-cloud');
    controller.abort();
    await assert.rejects(pending);
  });
});

test('type-ahead does not wake again within the throttle', async () => {
  const mock: Mock = { online: false, wake: { status: 200, body: '{"data":{"status":"starting","failure":""}}' }, wakes: 0, relays: [], bridgeReads: 0 };
  await withMock(mock, async () => {
    const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
    for (const q of ['dead', 'dead ends', 'dead ends in']) {
      const controller = new AbortController();
      let waking = false;
      const pending = recallEncrypted(q, 'owner-1', { limit: 10, signal: controller.signal, onWaking: () => { waking = true; } });
      await waitFor(() => waking);
      assert.equal(waking, true, `${q}: still reported as waking`);
      controller.abort(); // superseded by the next keystroke
      await assert.rejects(pending);
    }
    assert.equal(mock.wakes, 1, 'one wake for the whole burst of typing');
  });
});

test('a held cloud bridge (409) or none at all is not waited for', async () => {
  for (const wake of [
    { status: 409, body: '{"error":{"code":"conflict","message":"the cloud bridge cannot be started right now","details":{"cause":"user_stop"}}}' },
    { status: 200, body: '{"data":{"status":"off","failure":""}}' },
    { status: 200, body: '{"data":{"status":"start_failed","failure":"unavailable"}}' },
  ]) {
    const mock: Mock = { online: false, wake, wakes: 0, relays: [], bridgeReads: 0 };
    await withMock(mock, async () => {
      const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
      let waking = 0;
      const started = Date.now();
      await assert.rejects(
        recallEncrypted('dead ends in auth', 'owner-1', { limit: 10, onWaking: () => { waking += 1; } }),
        (e: any) => e?.code === 'bridge_offline',
      );
      assert.equal(mock.wakes, 1, `${wake.body}: asked once`);
      assert.equal(waking, 0, `${wake.body}: never reported as waking`);
      assert.ok(Date.now() - started < 1500, `${wake.body}: no waiting`);
      assert.equal(mock.relays.length, 0);
    });
  }
});
