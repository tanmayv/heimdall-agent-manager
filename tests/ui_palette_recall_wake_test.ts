import test from 'node:test';
import assert from 'node:assert/strict';

// P-cloud4 RC3 (REQ-CLD-19/20/21): palette recall with no online search Bridge wakes the
// owner's cloud bridge through POST /remote-bridge/wake (the hub's admission and default
// retry, never clearing a hold), says it is waking, and answers once the bridge is
// online. A recent wake is not repeated by type-ahead (per owner); a hold shows its own
// fixed copy; a failed, off or absent cloud bridge is not waited for. Neither the wake
// nor the relay carries the query in clear.

const OWNER = 'owner-1';
const QUERY = 'dead ends in auth';
const READY = { bridge_id: 'brg-cloud', status: 'online', runtime_connected: true, vault_status: 'unlocked', task_chain_search_ready: true };

type Mock = {
  online: boolean;
  wake: { status: number; body: string };
  wakes: number;
  wakeBodies: string[];
  relays: any[];
  relayBodies: string[];
  answer: boolean; // answer the relay with a sealed recall reply
};
const mockOf = (wake: Mock['wake'], answer = false): Mock => ({ online: false, wake, wakes: 0, wakeBodies: [], relays: [], relayBodies: [], answer });
const STARTING = { status: 200, body: '{"data":{"status":"starting","failure":""}}' };
const held = (cause: string) => ({ status: 409, body: JSON.stringify({ error: { code: 'conflict', message: 'the cloud bridge cannot be started right now', cause } }) });

async function withMock(mock: Mock, run: () => Promise<void>) {
  const { deriveTaskChainSearchKey, setActiveTaskChainSearchKey } = await import('../src/ui/utils/taskChainSearchKey.ts');
  const search = await import('../src/ui/utils/taskChainSearch.ts');
  const key = await deriveTaskChainSearchKey('71'.repeat(32), 1);
  setActiveTaskChainSearchKey(key);
  search.resetRecallWakeForTests();
  const originalFetch = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = String(input?.url ?? input);
    if (url.endsWith('/bridges')) {
      return new Response(JSON.stringify({ bridges: mock.online ? [READY] : [{ ...READY, status: 'offline', runtime_connected: false }] }), { status: 200, headers: { 'Content-Type': 'application/json' } });
    }
    if (url.endsWith('/remote-bridge/wake')) {
      mock.wakes += 1;
      mock.wakeBodies.push(String(init.body ?? ''));
      return new Response(mock.wake.body, { status: mock.wake.status, headers: { 'Content-Type': 'application/json' } });
    }
    if (url.endsWith('/task-chains/search/relay/cancel')) return new Response('{"data":{"sent":true}}', { status: 200 });
    if (url.endsWith('/task-chains/search/relay')) {
      const body = JSON.parse(init.body);
      mock.relays.push(body);
      mock.relayBodies.push(String(init.body));
      if (mock.answer) {
        // Play the bridge: a sealed reply bound to this owner, bridge and request.
        const reply = { op: 'recall', request_id: body.request_id, bridge_id: body.bridge_id, bundle: { items: [{ id: 'task_seeded', title: 'seeded' }], mode: 'lexical', warnings: [] } };
        const envelope = await search.sealTaskChainSearch(reply, key, search.taskChainSearchAad(OWNER, body.bridge_id, body.request_id, 'response', body.expires_at_ms, key.epoch));
        return new Response(JSON.stringify({ data: { ok: true, envelope } }), { status: 200, headers: { 'Content-Type': 'application/json' } });
      }
      return new Promise((_, reject) => init.signal?.addEventListener('abort', () => reject(new DOMException('aborted', 'AbortError'))));
    }
    throw new Error(`unexpected fetch ${url}`);
  }) as typeof fetch;
  try {
    await run();
  } finally {
    globalThis.fetch = originalFetch;
    setActiveTaskChainSearchKey(null);
    search.resetRecallWakeForTests();
  }
}

const waitFor = async (cond: () => boolean, ms = 6000) => {
  const end = Date.now() + ms;
  while (!cond() && Date.now() < end) await new Promise((r) => setTimeout(r, 20));
};

test('a sleeping cloud bridge is woken once, reported as waking, then answers', async () => {
  const mock = mockOf(STARTING, true);
  await withMock(mock, async () => {
    const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
    let waking = 0;
    const pending = recallEncrypted(QUERY, OWNER, { limit: 10, onWaking: () => { waking += 1; } });
    await waitFor(() => waking > 0);
    assert.equal(mock.wakes, 1, 'one wake request');
    assert.equal(waking, 1, 'the palette is told it is waking');
    assert.equal(mock.relays.length, 0, 'nothing is relayed while it sleeps');
    mock.online = true;
    const res = await pending;
    assert.equal(res.bridge_id, 'brg-cloud', 'answered by the woken bridge');
    assert.deepEqual(res.bundle.items.map((i: any) => i.id), ['task_seeded'], 'results after the wake');
    // Hub-blind: the wake has no body beyond {}, and neither request carries the query.
    assert.deepEqual(mock.wakeBodies, ['{}']);
    for (const word of QUERY.split(' ')) {
      if (word.length < 4) continue;
      assert.equal(mock.wakeBodies[0].includes(word), false, `wake has no "${word}"`);
      assert.equal(mock.relayBodies[0].includes(word), false, `relay has no "${word}" in clear`);
    }
  });
});

test('type-ahead does not wake again within the throttle; another owner does', async () => {
  const mock = mockOf(STARTING);
  await withMock(mock, async () => {
    const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
    const burst = async (owner: string, q: string) => {
      const controller = new AbortController();
      let waking = false;
      const pending = recallEncrypted(q, owner, { limit: 10, signal: controller.signal, onWaking: () => { waking = true; } });
      await waitFor(() => waking);
      assert.equal(waking, true, `${owner} ${q}: reported as waking`);
      controller.abort(); // superseded by the next keystroke
      await assert.rejects(pending);
    };
    for (const q of ['dead', 'dead ends', 'dead ends in']) await burst(OWNER, q);
    assert.equal(mock.wakes, 1, 'one wake for the whole burst of typing');
    await burst('owner-2', 'dead ends');
    assert.equal(mock.wakes, 2, 'an account switch asks again for the new owner');
  });
});

test('a held cloud bridge shows its own hint, also on type-ahead, and is not waited for', async () => {
  const { recallErrorMessage } = await import('../src/ui/components/ui/patterns/paletteSources.ts');
  const cases: Array<[string, string, RegExp]> = [
    ['user_stop', 'cloud_bridge_stopped', /stopped\. Start it in Settings/],
    ['limit_reached', 'cloud_bridge_limit_reached', /this month's cloud bridge hours/],
    ['paused', 'cloud_bridge_paused', /paused on this hub/],
    // Hobbyist gate: the wake answers 409 plan_required like a hold, and the hint names the plan.
    ['plan_required', 'cloud_bridge_plan_required', /part of the Hobbyist plan/],
  ];
  for (const [cause, code, copy] of cases) {
    const mock = mockOf(held(cause));
    await withMock(mock, async () => {
      const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
      for (const q of [QUERY, 'dead ends again']) {
        let waking = 0;
        const started = Date.now();
        await assert.rejects(recallEncrypted(q, OWNER, { limit: 10, onWaking: () => { waking += 1; } }), (e: any) => e?.code === code);
        assert.equal(waking, 0, `${cause}: never reported as waking`);
        assert.ok(Date.now() - started < 1500, `${cause}: no waiting`);
      }
      assert.equal(mock.wakes, 1, `${cause}: asked once; type-ahead keeps the hint`);
      assert.equal(mock.relays.length, 0);
      assert.match(recallErrorMessage(code), copy);
      assert.equal(recallErrorMessage(code).includes('cannot be started'), false, 'fixed copy, never the hub text');
    });
  }
});

test('an off, failed or absent cloud bridge keeps the no-bridge message', async () => {
  const { recallErrorMessage } = await import('../src/ui/components/ui/patterns/paletteSources.ts');
  for (const wake of [
    { status: 200, body: '{"data":{"status":"off","failure":""}}' },
    { status: 200, body: '{"data":{"status":"start_failed","failure":"unavailable"}}' },
    { status: 404, body: '{"error":{"code":"not_found","message":"no route"}}' },
  ]) {
    const mock = mockOf(wake);
    await withMock(mock, async () => {
      const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
      let waking = 0;
      await assert.rejects(recallEncrypted(QUERY, OWNER, { limit: 10, onWaking: () => { waking += 1; } }), (e: any) => e?.code === 'bridge_offline');
      assert.equal(waking, 0, `${wake.body}: never reported as waking`);
      assert.equal(mock.relays.length, 0);
    });
  }
  assert.match(recallErrorMessage('bridge_offline'), /No bridge is online, so recall can't run/);
});
