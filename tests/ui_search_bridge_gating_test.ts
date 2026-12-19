import test from 'node:test';
import assert from 'node:assert/strict';

// REQ-SR-4/5 (incident 2026-12-19): the palette's Recall tab said "No unlocked bridge
// is online" for a bridge that was online and unlocked, because recall was gated on
// task_chain_search_ready (the chain-title index), not on the recall index. Recall now
// uses recall_ready (falling back to connected + unlocked for an older bridge), chain
// search keeps task_chain_search_ready, and each unavailable state has its own words.

const online = { status: 'online', runtime_connected: true };
const unlocked = { ...online, vault_status: 'unlocked' };

test('recall uses a recall-ready bridge even when its chain index is not ready', async () => {
  const { selectSearchBridges } = await import('../src/ui/utils/taskChainSearch.ts');
  const incident = { bridge_id: 'mac-mini', ...unlocked, task_chain_search_ready: false, recall_ready: true, task_chain_search_last_error: 'decrypt' };
  assert.deepEqual(selectSearchBridges([incident], 'recall'), { candidates: [incident], reason: '' });
  // Chain search on the same bridge is honestly an index error, not "offline".
  assert.deepEqual(selectSearchBridges([incident], 'chain_search'), { candidates: [], reason: 'search_index_error' });
});

test('an older bridge without recall_ready falls back to connected + unlocked, after reporting bridges', async () => {
  const { selectSearchBridges } = await import('../src/ui/utils/taskChainSearch.ts');
  const legacy = { bridge_id: 'old', ...unlocked, task_chain_search_ready: false };
  const current = { bridge_id: 'new', ...unlocked, task_chain_search_ready: false, recall_ready: true };
  const building = { bridge_id: 'building', ...unlocked, recall_ready: false };
  assert.deepEqual(selectSearchBridges([legacy], 'recall').candidates, [legacy]);
  assert.deepEqual(selectSearchBridges([legacy, building, current], 'recall').candidates, [current, legacy], 'reporting bridge first; a not-ready one is skipped');
  assert.deepEqual(selectSearchBridges([building], 'recall'), { candidates: [], reason: 'search_not_ready' });
});

test('the reason names the most fundamental missing piece', async () => {
  const { selectSearchBridges } = await import('../src/ui/utils/taskChainSearch.ts');
  for (const purpose of ['recall', 'chain_search'] as const) {
    assert.equal(selectSearchBridges([], purpose).reason, 'bridge_offline');
    assert.equal(selectSearchBridges([{ bridge_id: 'a', status: 'online', runtime_connected: false, vault_status: 'unlocked', recall_ready: true, task_chain_search_ready: true }], purpose).reason, 'bridge_offline', 'runtime_connected decides, not status');
    assert.equal(selectSearchBridges([{ bridge_id: 'a', ...online, vault_status: 'locked', recall_ready: true, task_chain_search_ready: true }], purpose).reason, 'bridge_vault_locked');
    assert.equal(selectSearchBridges([{ bridge_id: 'a', ...online, vault_status: '' }], purpose).reason, 'bridge_vault_locked', 'unreported vault is not unlocked');
    assert.equal(selectSearchBridges([{ ...unlocked, recall_ready: true, task_chain_search_ready: true }], purpose).reason, 'bridge_offline', 'a row without an id is unusable');
  }
  assert.equal(selectSearchBridges([{ bridge_id: 'a', ...unlocked, task_chain_search_ready: false }], 'chain_search').reason, 'search_not_ready');
  // A degraded but ready chain index still serves.
  const degraded = { bridge_id: 'a', ...unlocked, task_chain_search_ready: true, task_chain_search_skipped: 1, task_chain_search_last_error: 'decrypt' };
  assert.deepEqual(selectSearchBridges([degraded], 'chain_search').candidates, [degraded]);
});

test('every unavailable state has its own honest message; the offline text is reserved for offline', async () => {
  const { recallErrorMessage } = await import('../src/ui/components/ui/patterns/paletteSources.ts');
  const { taskChainSearchErrorMessage } = await import('../src/ui/utils/taskChainSearch.ts');
  const states = ['bridge_offline', 'bridge_vault_locked', 'search_not_ready', 'search_index_error'];
  for (const [name, message] of [
    ['recall', (code: string) => recallErrorMessage(code)],
    ['chain search', (code: string) => taskChainSearchErrorMessage({ code })],
  ] as const) {
    const texts = states.map((code) => message(code));
    assert.equal(new Set(texts).size, states.length, `${name}: distinct messages`);
    for (const text of texts) {
      assert.doesNotMatch(text, /No unlocked bridge is online/i, `${name}: the misleading text is gone`);
      assert.notEqual(text, message('some_unknown_code'), `${name}: no state falls through to the generic text`);
    }
    assert.match(message('bridge_offline'), /No bridge is online/);
    assert.match(message('bridge_vault_locked'), /online, but its vault is locked/);
    assert.match(message('search_not_ready'), /still building/);
    assert.match(message('search_index_error'), /failed to build/);
    for (const code of ['bridge_vault_locked', 'search_not_ready', 'search_index_error']) {
      assert.doesNotMatch(message(code), /No bridge is online/, `${name}: ${code} never claims the bridge is offline`);
    }
  }
});

async function withRelay(
  bridges: unknown[],
  relayAnswer: (body: any) => unknown,
  run: (relays: any[]) => Promise<void>,
) {
  const { deriveTaskChainSearchKey, setActiveTaskChainSearchKey } = await import('../src/ui/utils/taskChainSearchKey.ts');
  setActiveTaskChainSearchKey(await deriveTaskChainSearchKey('72'.repeat(32), 1));
  const originalFetch = globalThis.fetch;
  const relays: any[] = [];
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = String(input?.url ?? input);
    if (url.endsWith('/bridges')) return new Response(JSON.stringify({ bridges }), { status: 200, headers: { 'Content-Type': 'application/json' } });
    if (url.endsWith('/task-chains/search/relay/cancel')) return new Response('{"data":{"sent":true}}', { status: 200 });
    if (url.endsWith('/task-chains/search/relay')) {
      const body = JSON.parse(init.body);
      relays.push(body);
      return new Response(JSON.stringify(relayAnswer(body)), { status: 200, headers: { 'Content-Type': 'application/json' } });
    }
    throw new Error(`unexpected fetch ${url}`);
  }) as typeof fetch;
  try {
    await run(relays);
  } finally {
    globalThis.fetch = originalFetch;
    setActiveTaskChainSearchKey(null);
  }
}

test('palette recall relays to the incident bridge instead of reporting it offline', async () => {
  const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
  const bridges = [{ bridge_id: 'mac-mini', ...unlocked, task_chain_search_ready: false, recall_ready: true }];
  await withRelay(bridges, () => ({ data: { ok: false, error: { cause: 'bridge_timeout' } } }), async (relays) => {
    await assert.rejects(recallEncrypted('dead ends', 'owner-1', { limit: 5 }), (error: any) => error.code === 'bridge_timeout');
    assert.equal(relays.length, 1, 'the relay reached the bridge');
    assert.equal(relays[0].bridge_id, 'mac-mini');
  });
});

test("an older bridge's own search_not_ready answer is what the palette shows", async () => {
  const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
  const { recallErrorMessage } = await import('../src/ui/components/ui/patterns/paletteSources.ts');
  const bridges = [{ bridge_id: 'old', ...unlocked, task_chain_search_ready: false }];
  await withRelay(bridges, () => ({ data: { ok: false, error: { cause: 'search_not_ready' } } }), async (relays) => {
    let code = '';
    await assert.rejects(recallEncrypted('dead ends', 'owner-1', { limit: 5 }), (error: any) => { code = error.code; return true; });
    assert.equal(relays.length, 1, 'the fallback bridge was asked');
    assert.equal(code, 'search_not_ready');
    assert.match(recallErrorMessage(code), /still building/);
  });
});

test('recall with only a locked bridge fails with bridge_vault_locked and sends no relay', async () => {
  const { recallEncrypted } = await import('../src/ui/utils/taskChainSearch.ts');
  const bridges = [{ bridge_id: 'mac-mini', ...online, vault_status: 'locked', recall_ready: true }];
  await withRelay(bridges, () => ({}), async (relays) => {
    await assert.rejects(recallEncrypted('dead ends', 'owner-1', { limit: 5 }), (error: any) => error.code === 'bridge_vault_locked' && error.status === 409);
    assert.equal(relays.length, 0);
  });
});
