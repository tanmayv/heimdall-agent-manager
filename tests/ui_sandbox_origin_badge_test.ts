// Sandboxed agents (M1.9): content a sandboxed agent wrote carries a small
// "sandbox" badge next to its author; host content carries none.
// node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_sandbox_origin_badge_test.ts
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';
import { JSDOM } from 'jsdom';
import { makeVaultStore, lockVaultFully } from './helpers/vaultEndpointHarness.ts';

const { default: ChatMessageList } = await import('../src/ui/components/chat/ChatMessageList.tsx');
const { TaskCommentsThread } = await import('../src/ui/components/taskchain/TaskCommentsThread.tsx');
const { normalizeContentOrigin, SANDBOX_ORIGIN_TITLE } = await import('../src/ui/components/agents/SandboxOriginBadge.tsx');
const { Provider } = await import('react-redux');
const { createRoot } = await import('react-dom/client');

function json(body: unknown, status = 200) {
  return { ok: status < 400, status, headers: { get: () => 'application/json' }, json: async () => body, text: async () => JSON.stringify(body) } as unknown as Response;
}

async function withUI(fetchBody: (url: string) => unknown, run: (h: { render: (node: React.ReactNode) => Promise<void>; q: (id: string) => Element | null }) => Promise<void>) {
  const dom = new JSDOM('<!DOCTYPE html><div id="root"></div>', { url: 'http://localhost', pretendToBeVisual: true });
  // Like the other jsdom harnesses, leave the timer-backed rAF globals installed for
  // RTK's delayed subscription cleanup after the window has closed.
  const keys = ['window', 'document', 'HTMLElement', 'Node', 'CustomEvent', 'IS_REACT_ACT_ENVIRONMENT', 'fetch'];
  const saved = new Map(keys.map((k) => [k, (globalThis as any)[k]]));
  for (const k of ['window', 'document', 'HTMLElement', 'Node', 'CustomEvent']) (globalThis as any)[k] = (dom.window as any)[k];
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  (globalThis as any).requestAnimationFrame = (cb: any) => setTimeout(() => cb(Date.now()), 0);
  (globalThis as any).cancelAnimationFrame = clearTimeout;
  dom.window.requestAnimationFrame = (globalThis as any).requestAnimationFrame;
  dom.window.cancelAnimationFrame = clearTimeout as any;
  dom.window.HTMLElement.prototype.scrollTo = function () {};
  dom.window.HTMLElement.prototype.scrollIntoView = function () {};
  dom.window.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} }) as any;
  (globalThis as any).fetch = async (input: any) => json(fetchBody(String(input?.url ?? input)));
  const store = await makeVaultStore();
  const root = createRoot(dom.window.document.getElementById('root')!);
  const render = async (node: React.ReactNode) => {
    await act(async () => { root.render(React.createElement(Provider, { store }, node)); });
    for (let i = 0; i < 5; i++) await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
  };
  try {
    await run({ render, q: (id) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) });
  } finally {
    await act(async () => root.unmount());
    await lockVaultFully(store);
    await new Promise((r) => setTimeout(r, 30));
    dom.window.close();
    for (const [k, v] of saved) (globalThis as any)[k] = v;
  }
}

const row = (id: string, origin?: '' | 'sandbox') => ({
  key: id, messageId: id, body: `Body ${id}`, isUser: false, createdUnixMs: 1_700_000_000_000, deliveredUnixMs: 0,
  readUnixMs: 0, deliveryFailedUnixMs: 0, deliveryError: '', sending: false, authorLabel: 'Agent', messageType: 'text', origin,
});

test('only the hub value "sandbox" marks content', () => {
  assert.equal(normalizeContentOrigin('sandbox'), 'sandbox');
  assert.equal(normalizeContentOrigin(''), '');
  assert.equal(normalizeContentOrigin(undefined), '');
  assert.equal(normalizeContentOrigin('SANDBOX'), '');
  assert.equal(normalizeContentOrigin('telegram/abc'), '');
});

test('chat bubble shows the sandbox badge only for sandbox-written messages', async () => {
  await withUI(() => ({ data: {} }), async ({ render, q }) => {
    await render(React.createElement(ChatMessageList, {
      conversationKey: 'chat_sbx', debugPrefix: 'chat', messages: [row('boxed', 'sandbox'), row('hosted', ''), row('legacy')],
      renderMessageBody: ({ message }: any) => React.createElement('p', null, message.body),
    } as any));
    const badge = q('chat-message-boxed-sandbox-origin');
    assert.ok(badge, 'badge on the sandbox message');
    assert.equal(badge!.textContent, 'sandbox');
    assert.equal(badge!.getAttribute('title'), SANDBOX_ORIGIN_TITLE);
    assert.equal(q('chat-message-hosted-sandbox-origin'), null, 'no badge on host content');
    assert.equal(q('chat-message-legacy-sandbox-origin'), null, 'no badge without an origin');
  });
});

test('task comment header shows the sandbox badge next to the author', async () => {
  const comments = [
    { comment_id: 'cmt_box', task_id: 'task_1', chain_id: 'chain_1', author_agent_instance_id: 'inst_box', author_display_name: 'Boxed worker', author_user_id: 'u1', body: 'from the box', created_at: '', origin: 'sandbox' },
    { comment_id: 'cmt_host', task_id: 'task_1', chain_id: 'chain_1', author_agent_instance_id: 'inst_host', author_display_name: 'Host coordinator', author_user_id: 'u1', body: 'from the host', created_at: '', origin: '' },
  ];
  await withUI((url) => (url.includes('/comments') ? { data: comments } : { data: {} }), async ({ render, q }) => {
    await render(React.createElement(TaskCommentsThread, { chainId: 'chain_1', taskId: 'task_1', enabled: true }));
    assert.ok(q('taskchain-task-comment-body-task_1-0') || q('taskchain-task-comment-task_1-0'), 'comments rendered');
    const badge = q('taskchain-task-comment-sandbox-origin-task_1-0');
    assert.ok(badge, 'badge on the sandbox comment');
    assert.equal(badge!.getAttribute('title'), SANDBOX_ORIGIN_TITLE);
    assert.equal(badge!.previousElementSibling?.getAttribute('data-debug-id'), 'taskchain-task-comment-author-task_1-0', 'beside the author');
    assert.equal(q('taskchain-task-comment-sandbox-origin-task_1-1'), null, 'no badge on the host comment');
  });
});
