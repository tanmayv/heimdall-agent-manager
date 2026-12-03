import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import { makeVaultStore, unlockVault, lockVaultFully, clearActiveKey } from './helpers/vaultEndpointHarness.ts';
import { chatEndpoints } from '../src/ui/api/endpoints/chats.ts';
import { decryptVaultText } from '../src/ui/utils/vaultContent.ts';
import { prepareChatWriteIntent, restoreChatWriteIntent } from '../src/ui/utils/chatWriteIntent.ts';

const keyHex = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
test('one normal sealed chat endpoint handles ordinary, typed-call and spoken inputs', async () => {
  const store = await makeVaultStore();
  const vault = await unlockVault(store, keyHex);
  const requests: Array<{ path: string; method?: string; credentials?: string; body: any }> = [];
  const fetchOriginal = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    requests.push({ path: String(input), method: init?.method, credentials: init?.credentials,
      body: JSON.parse(String(init?.body)) });
    return Response.json({ data: { message_id: 'msg_' + requests.length } }, { status: 201 });
  };
  const common = { conversationId: 'chat_fixture', body: 'Use the normal message pipeline', artifactIds: ['art_fixture'] };
  const typed = { source: 'typed', utterance_id: 'typed-one' } as const;
  const spoken = { source: 'call', utterance_id: 'spoken-one', interrupted_reply_id: 'reply-before', heard_until: 7 } as const;
  const callFocus = { session_id: 'call_fixture', device_id: 'tab_fixture', epoch: 2 };
  try {
    for (const voice of [undefined, typed, spoken]) {
      await store.dispatch(chatEndpoints.endpoints.sendConversationMessage.initiate({ ...common, voice, callFocus: voice === spoken ? callFocus : undefined })).unwrap();
    }
    assert.equal(requests.length, 3);
    for (const [i, { body, path, method, credentials }] of requests.entries()) {
      assert.equal(path, '/api/v1/chats/chat_fixture/messages');
      assert.equal(method, 'POST');
      assert.equal(credentials, 'include');
      assert.match(body.body, /^vault:v2:/);
      assert.equal(await decryptVaultText(body.body, vault), common.body);
      assert.deepEqual(body.artifact_ids, common.artifactIds);
      assert.equal(JSON.stringify(body).includes(common.body), false);
      assert.deepEqual(body.call_focus, i === 2 ? callFocus : undefined);
      assert.deepEqual(body.metadata, [undefined, { voice: typed }, { voice: spoken }][i]);
    }
    await lockVaultFully(store);
    await assert.rejects(store.dispatch(chatEndpoints.endpoints.sendConversationMessage.initiate({ ...common, voice: spoken })).unwrap());
    assert.equal(requests.length, 3);
  } finally {
    globalThis.fetch = fetchOriginal;
    store.dispatch(chatEndpoints.util.resetApiState());
    await clearActiveKey();
  }
});

test('shared bot recovery retries the same sealed body and call metadata', async () => {
  const dom = new JSDOM('', { url: 'https://fixture.test/' });
  const originalWindow = globalThis.window;
  globalThis.window = dom.window as any;
  const store = await makeVaultStore();
  const vault = await unlockVault(store, keyHex);
  const first = { source: 'typed', utterance_id: 'original' } as const;
  try {
    const a = await prepareChatWriteIntent('user', 'chat_bot', 'same words', [], vault, first);
    const b = await prepareChatWriteIntent('user', 'chat_bot', 'same words', [], vault, { ...first, utterance_id: 'retry' });
    const recovered = await restoreChatWriteIntent('user', 'chat_bot', vault);
    assert.equal(a.key, b.key);
    assert.equal(a.body, b.body);
    assert.deepEqual(b.voice, first);
    assert.deepEqual(recovered?.voice, first);
    assert.equal(recovered?.body, a.body);
    assert.equal(Object.values(dom.window.localStorage).some(value => value.includes('same words') || value.includes('original')), false);
    recovered?.confirm();
    assert.equal(await restoreChatWriteIntent('user', 'chat_bot', vault), null);
  } finally {
    await clearActiveKey();
    dom.window.close();
    globalThis.window = originalWindow;
  }
});
