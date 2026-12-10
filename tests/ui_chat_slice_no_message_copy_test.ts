// REQ-MEM-UI-3: chat.chats held a second copy of every message of every conversation the tab
// had seen, and nothing read it (the panes render from the RTK Query caches). It is removed:
// receiving pages and live messages must not accumulate message bodies in the chat slice.
import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import * as chatSlice from '../src/ui/store/chatSlice.ts';

const reducer = chatSlice.default;

test('the chat slice keeps no per-conversation message copy', () => {
  let state = reducer(undefined, { type: '@@init' });
  assert.equal('chats' in state, false);
  for (let i = 0; i < 100; i++) {
    state = reducer(state, chatSlice.receiveChatPage({
      agentId: `inst_${i}`,
      messages: [{ id: `m_${i}`, author: 'agent', body: 'x'.repeat(1000) }],
      nextCursor: 0,
      isAppend: false,
      markedRead: false,
    }));
  }
  assert.equal('chats' in state, false);
  assert.ok(JSON.stringify(state).length < 20_000, 'no message bodies retained');
  assert.equal(state.chatsCursor.inst_99, 0);
});

test('the write-only actions and their dispatches are gone', () => {
  assert.equal('appendMessage' in chatSlice, false);
  assert.equal('patchChatMessageStatus' in chatSlice, false);
  for (const file of ['src/ui/api/wsInvalidation.ts', 'src/ui/api/endpoints/chats.ts', 'src/ui/store/chainViewSlice.ts', 'src/ui/store/chatSlice.ts']) {
    const source = readFileSync(new URL(`../${file}`, import.meta.url), 'utf8');
    assert.doesNotMatch(source, /appendMessage|chat\/appendMessage|patchChatMessageStatus|state\.chats\b/, file);
  }
});
