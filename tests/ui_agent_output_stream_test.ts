import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { JSDOM } from 'jsdom';
import AgentOutputBlocks from '../src/ui/components/chat/AgentOutputBlocks.tsx';
import agentOutputReducer, {
  agentOutputPayloadFromEvent, agentOutputSegmentReceived, agentRepliesLoaded, agentReplyReceived, newestAgentReplyId, selectAgentOutputTurns,
} from '../src/ui/store/agentOutputSlice.ts';

// G12: agent output is streamed, not stored. These cover the UI half: the
// muted live block, collapse/expand on turn end, UI-memory-only state, and a
// new agent reply dropping earlier blocks.

const segment = (turn: number, revision: number, status = 'pending', body = `turn ${turn} text r${revision}`, part = 0) => ({
  type: 'agent_output', event: 'assistant_segment', conversation_id: 'chat_g12', agent_instance_id: 'inst_g12',
  turn_id: part ? `ham:epoch:${turn}:s${part}` : `ham:epoch:${turn}`, message_id: `msg_${turn}_${part}`,
  launch_epoch: 'epoch', revision, message_status: status, stop_reason: status === 'complete' ? 'end_turn' : '', input_ids: [], body,
});

function makeStore() {
  return configureStore({ reducer: { agentOutput: agentOutputReducer, vault: (s = {}) => s } });
}

function withDom<T>(run: (dom: JSDOM) => Promise<T>): Promise<T> {
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.test/', pretendToBeVisual: true });
  const names = ['window', 'document', 'HTMLElement', 'Node', 'IS_REACT_ACT_ENVIRONMENT', 'localStorage', 'sessionStorage'];
  const previous = Object.fromEntries(names.map((name) => [name, (globalThis as any)[name]]));
  Object.assign(globalThis, { window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node, IS_REACT_ACT_ENVIRONMENT: true, localStorage: dom.window.localStorage, sessionStorage: dom.window.sessionStorage });
  return run(dom).finally(() => { dom.window.close(); Object.assign(globalThis, previous); });
}

async function mount(dom: JSDOM, store: ReturnType<typeof makeStore>) {
  const root = createRoot(dom.window.document.getElementById('root')!);
  await act(async () => root.render(React.createElement(Provider, { store, children: React.createElement(AgentOutputBlocks, { conversationId: 'chat_g12' }) })));
  return root;
}

const q = (dom: JSDOM, id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
const receive = async (store: ReturnType<typeof makeStore>, raw: any) => {
  const payload = agentOutputPayloadFromEvent(raw);
  assert.ok(payload);
  await act(async () => { store.dispatch(agentOutputSegmentReceived(payload!)); });
};

test('a live turn streams into a muted working block; stale revisions are ignored', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  assert.equal(q(dom, 'conversation-agent-output'), null, 'nothing streamed, nothing shown');
  await receive(store, segment(1, 1));
  const live = q(dom, 'conversation-agent-output-live-ham-epoch-1')!;
  assert.ok(live, 'the live block appears');
  assert.match(live.className, /text-muted/);
  assert.match(live.className, /text-xs/);
  assert.match(live.textContent!, /Working…/);
  assert.match(live.textContent!, /turn 1 text r1/);
  await receive(store, segment(1, 3));
  assert.match(live.textContent!, /turn 1 text r3/);
  await receive(store, segment(1, 2));
  assert.match(live.textContent!, /turn 1 text r3/, 'an older revision cannot regress the snapshot');
  // A tool boundary closes segment 0 without a stop reason: the turn keeps streaming.
  await receive(store, { ...segment(1, 4, 'complete'), stop_reason: '' });
  await receive(store, segment(1, 1, 'pending', 'after the tool', 1));
  const still = q(dom, 'conversation-agent-output-live-ham-epoch-1')!;
  assert.ok(still, 'a segment boundary is not a turn end');
  assert.match(still.textContent!, /after the tool/);
  await act(async () => root.unmount());
}));

test('a finished turn collapses to one line and expands on click', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  await receive(store, segment(1, 1, 'pending', 'First line of work\nsecond line'));
  await receive(store, segment(1, 2, 'complete', 'First line of work\nsecond line'));
  assert.equal(q(dom, 'conversation-agent-output-live-ham-epoch-1'), null, 'the live block collapses on turn end');
  const summary = q(dom, 'conversation-agent-output-summary-ham-epoch-1')!;
  assert.ok(summary);
  assert.equal(summary.getAttribute('aria-expanded'), 'false');
  assert.match(summary.textContent!, /Worked/);
  assert.match(summary.textContent!, /First line of work/);
  assert.doesNotMatch(summary.textContent!, /second line/, 'collapsed to one line');
  assert.equal(q(dom, 'conversation-agent-output-expanded-ham-epoch-1'), null);
  await act(async () => { summary.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true })); });
  const expanded = q(dom, 'conversation-agent-output-expanded-ham-epoch-1')!;
  assert.ok(expanded, 'click expands what streamed');
  assert.match(expanded.textContent!, /second line/);
  assert.equal(summary.getAttribute('aria-expanded'), 'true');
  await act(async () => { summary.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true })); });
  assert.equal(q(dom, 'conversation-agent-output-expanded-ham-epoch-1'), null, 'click collapses again');
  // A failed turn collapses too, labelled as interrupted; a newer turn ends older ones.
  await receive(store, segment(2, 1, 'failed', 'cut short'));
  assert.match(q(dom, 'conversation-agent-output-summary-ham-epoch-2')!.textContent!, /Interrupted/);
  await receive(store, segment(3, 1));
  await receive(store, segment(4, 1));
  assert.ok(q(dom, 'conversation-agent-output-summary-ham-epoch-3'), 'a new turn ends the previous one');
  assert.ok(q(dom, 'conversation-agent-output-live-ham-epoch-4'));
  await act(async () => root.unmount());
}));

test('streamed output lives only in UI memory: a reload or new mount has no blocks', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  await receive(store, segment(1, 1, 'complete', 'secret-ish narration'));
  assert.ok(q(dom, 'conversation-agent-output'));
  for (const storage of [dom.window.localStorage, dom.window.sessionStorage]) {
    for (let i = 0; i < storage.length; i++) {
      assert.doesNotMatch(String(storage.getItem(storage.key(i)!)), /narration|msg_1_0/, 'never written to browser storage');
    }
  }
  await act(async () => root.unmount());
  // A reload is a fresh store; a fresh mount reads only that store.
  const reloaded = makeStore();
  const again = await mount(dom, reloaded);
  assert.equal(q(dom, 'conversation-agent-output'), null);
  assert.deepEqual(selectAgentOutputTurns(reloaded.getState(), 'chat_g12'), []);
  await act(async () => again.unmount());
}));

test('a new agent message drops earlier finished blocks and keeps the live turn', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  await receive(store, segment(1, 1, 'complete'));
  await receive(store, segment(2, 1, 'complete'));
  await receive(store, segment(3, 1));
  assert.ok(q(dom, 'conversation-agent-output-summary-ham-epoch-1'));
  await act(async () => { store.dispatch(agentReplyReceived({ conversationId: 'chat_g12' })); });
  assert.equal(q(dom, 'conversation-agent-output-summary-ham-epoch-1'), null);
  assert.equal(q(dom, 'conversation-agent-output-summary-ham-epoch-2'), null);
  assert.equal(selectAgentOutputTurns(store.getState(), 'chat_g12').length, 1, 'the streaming turn stays');
  assert.equal(q(dom, 'conversation-agent-output'), null, 'but what it streamed before the reply is gone');
  await receive(store, segment(3, 1, 'pending', 'after the reply', 1));
  assert.match(q(dom, 'conversation-agent-output-live-ham-epoch-3')!.textContent!, /after the reply/);
  await receive(store, segment(3, 2, 'complete', 'after the reply', 1));
  await act(async () => { store.dispatch(agentReplyReceived({ conversationId: 'chat_g12' })); });
  assert.equal(q(dom, 'conversation-agent-output'), null);
  await act(async () => root.unmount());
}));

// ACP agents reply with `chat send`, a tool call inside the turn, so the reply
// always lands while its turn is still live. Only output after it is shown.
test('an agent reply mid-turn hides the output before it; later output still streams', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  const plan = (revision: number, step: string) => ({ ...segment(1, revision, 'pending', JSON.stringify({ entries: [{ content: step, status: 'pending' }] })), kind: 'plan', message_id: 'msg_plan' });
  const thought = (revision: number, body: string, status = 'pending') => ({ ...segment(1, revision, status, body), kind: 'thought', message_id: 'msg_thought' });
  await receive(store, segment(1, 1, 'pending', 'narration before the reply'));
  await receive(store, thought(1, 'pondering before'));
  await receive(store, plan(1, 'write fix'));
  await act(async () => { store.dispatch(agentReplyReceived({ conversationId: 'chat_g12' })); });
  let live = q(dom, 'conversation-agent-output-live-ham-epoch-1')!;
  assert.ok(live, 'the live turn stays');
  assert.doesNotMatch(live.textContent!, /narration before the reply|pondering before/);
  assert.match(live.textContent!, /write fix/, 'the plan is current state, not earlier output');
  // The tool boundary closes the old segment with one more revision: still hidden.
  await receive(store, { ...segment(1, 2, 'complete', 'narration before the reply'), stop_reason: '' });
  await receive(store, segment(1, 1, 'pending', 'narration after the reply', 1));
  await receive(store, thought(2, 'pondering before and after'));
  live = q(dom, 'conversation-agent-output-live-ham-epoch-1')!;
  assert.match(live.textContent!, /narration after the reply/);
  assert.doesNotMatch(live.textContent!, /narration before the reply/);
  const thinking = q(dom, 'conversation-agent-output-ham-epoch-1-thought')!;
  assert.match(thinking.textContent!, /and after/);
  assert.doesNotMatch(thinking.textContent!, /pondering before/, 'only thoughts after the reply');
  await receive(store, segment(1, 2, 'complete', 'narration after the reply', 1));
  const summary = q(dom, 'conversation-agent-output-summary-ham-epoch-1')!;
  assert.match(summary.textContent!, /narration after the reply/);
  await act(async () => root.unmount());
}));

test('a turn whose only output preceded the reply leaves no block when it ends', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  await receive(store, segment(1, 1, 'pending', 'said before replying'));
  await act(async () => { store.dispatch(agentReplyReceived({ conversationId: 'chat_g12' })); });
  await receive(store, segment(1, 2, 'complete', 'said before replying'));
  const turns = selectAgentOutputTurns(store.getState(), 'chat_g12');
  assert.equal(turns.length, 1);
  assert.equal(turns[0].finished, true, 'a hidden segment still ends its turn');
  assert.equal(q(dom, 'conversation-agent-output'), null, 'no empty Worked line');
  await act(async () => root.unmount());
}));

test('a late segment of a dropped turn neither returns it nor ends the live turn', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  await receive(store, segment(1, 2, 'complete', 'old turn'));
  await act(async () => { store.dispatch(agentReplyReceived({ conversationId: 'chat_g12' })); });
  await receive(store, segment(2, 1, 'pending', 'new turn'));
  // A retried POST (or a slow outbox) delivers an older turn's snapshot again.
  await receive(store, segment(1, 1, 'pending', 'old turn'));
  await receive(store, segment(1, 2, 'complete', 'old turn'));
  assert.equal(q(dom, 'conversation-agent-output-live-ham-epoch-1'), null);
  assert.equal(q(dom, 'conversation-agent-output-summary-ham-epoch-1'), null);
  const live = q(dom, 'conversation-agent-output-live-ham-epoch-2')!;
  assert.ok(live, 'the live turn keeps streaming');
  await receive(store, segment(2, 2, 'pending', 'new turn grows'));
  assert.match(live.textContent!, /new turn grows/);
  await act(async () => root.unmount());
}));

test('a turn first seen already finished does not end the live turn', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  await receive(store, segment(2, 1, 'pending', 'live work'));
  await receive(store, segment(1, 3, 'complete', 'late finish of an older turn'));
  assert.ok(q(dom, 'conversation-agent-output-live-ham-epoch-2'), 'still live');
  await receive(store, segment(2, 2, 'pending', 'live work continues'));
  assert.match(q(dom, 'conversation-agent-output-live-ham-epoch-2')!.textContent!, /live work continues/);
  await act(async () => root.unmount());
}));

test('a reply missed while disconnected clears once when the refetched page shows it', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  const loaded = (messageId: string) => act(async () => { store.dispatch(agentRepliesLoaded({ conversationId: 'chat_g12', newestReplyId: messageId })); });
  await receive(store, segment(1, 1, 'pending', 'before any page'));
  await loaded('msg_r1');
  assert.ok(q(dom, 'conversation-agent-output-live-ham-epoch-1'), 'the first page is only the baseline');
  await loaded('msg_r1');
  assert.ok(q(dom, 'conversation-agent-output-live-ham-epoch-1'), 'an unchanged page clears nothing');
  // The socket was down when msg_r2 was sent; the resync refetch shows it.
  await loaded('msg_r2');
  assert.ok(q(dom, 'conversation-agent-output') === null, 'the missed reply clears');
  await receive(store, segment(1, 1, 'pending', 'after the missed reply', 1));
  await loaded('msg_r2');
  // A page fetched before msg_r2 that resolves late, and a late event for it.
  await loaded('msg_r1');
  await act(async () => { store.dispatch(agentReplyReceived({ conversationId: 'chat_g12', messageId: 'msg_r2' })); });
  assert.match(q(dom, 'conversation-agent-output-live-ham-epoch-1')!.textContent!, /after the missed reply/, 'each reply clears once');
  await act(async () => root.unmount());
}));

test('a reply seen on the socket is not cleared again by its refetch', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  await act(async () => { store.dispatch(agentReplyReceived({ conversationId: 'chat_g12', messageId: 'msg_r1' })); });
  await receive(store, segment(1, 1, 'pending', 'after the reply'));
  await act(async () => { store.dispatch(agentRepliesLoaded({ conversationId: 'chat_g12', newestReplyId: 'msg_r1' })); });
  assert.match(q(dom, 'conversation-agent-output-live-ham-epoch-1')!.textContent!, /after the reply/);
  // Another conversation's page never touches this one.
  await act(async () => { store.dispatch(agentRepliesLoaded({ conversationId: 'chat_other', newestReplyId: 'msg_x' })); });
  assert.ok(q(dom, 'conversation-agent-output-live-ham-epoch-1'));
  await act(async () => root.unmount());
}));

test('only an agent message to the user clears: agent-to-agent sends do not', async () => {
  const { installWindowShim, makeVaultStore, installFetchCapture } = await import('./helpers/vaultEndpointHarness.ts');
  installWindowShim();
  const store: any = await makeVaultStore({ extraReducers: { agentOutput: agentOutputReducer } });
  installFetchCapture();
  const ws = await import('../src/ui/api/wsInvalidation.ts');
  ws.handleUserWsEvent(store.dispatch, segment(1, 1, 'complete'));
  ws.handleUserWsEvent(store.dispatch, { type: 'chat_event', event: 'chat_updated', direction: 'agent_to_agent', conversation_id: 'chat_g12',
    agent_instance_id: 'inst_g12', message_id: 'msg_peer', fetch_required: true, fetch_kind: 'chat_message', fetch_id: 'msg_peer' });
  assert.equal(selectAgentOutputTurns(store.getState(), 'chat_g12').length, 1);
  ws.resetQueuedInvalidations();
});

test('newestAgentReplyId reads a newest-first page and skips user, agent-to-agent and system rows', () => {
  assert.equal(newestAgentReplyId([
    { message_id: 'm6', direction: 'agent_to_user', message_type: 'configuration_change' },
    { message_id: 'm5', direction: 'agent_to_user', message_type: 'system' },
    { message_id: 'm4', direction: 'agent_to_agent' },
    { message_id: 'm3', direction: 'user_to_agent' },
    { message_id: 'm2', direction: 'agent_to_user', message_type: 'multi_question' },
    { message_id: 'm1', direction: 'agent_to_user', message_type: 'text' },
  ]), 'm2');
  assert.equal(newestAgentReplyId([]), '');
});

test('the real WS funnel routes agent_output to the slice and an agent reply prunes it, with no fetch', async () => {
  const { installWindowShim, makeVaultStore, installFetchCapture } = await import('./helpers/vaultEndpointHarness.ts');
  installWindowShim();
  const store: any = await makeVaultStore({ extraReducers: { agentOutput: agentOutputReducer } });
  const net = installFetchCapture();
  const ws = await import('../src/ui/api/wsInvalidation.ts');
  ws.handleUserWsEvent(store.dispatch, segment(1, 1, 'complete'));
  ws.handleUserWsEvent(store.dispatch, segment(2, 1));
  assert.equal(selectAgentOutputTurns(store.getState(), 'chat_g12').length, 2);
  await new Promise((resolve) => setTimeout(resolve, 150));
  assert.equal(net.requests.length, 0, 'a streamed segment never refetches anything');
  ws.handleUserWsEvent(store.dispatch, { type: 'chat_event', event: 'chat_updated', direction: 'agent_to_user', conversation_id: 'chat_g12',
    agent_instance_id: 'inst_g12', message_id: 'msg_reply', fetch_required: true, fetch_kind: 'chat_message', fetch_id: 'msg_reply' });
  const turns = selectAgentOutputTurns(store.getState(), 'chat_g12');
  assert.deepEqual(turns.map((turn: any) => turn.turnKey), ['ham:epoch:2'], 'the reply drops finished turns before it');
  ws.resetQueuedInvalidations();
});

test('thoughts and plans stream into the same live block, plan first', () => withDom(async (dom) => {
  const store = makeStore();
  const root = await mount(dom, store);
  await receive(store, { ...segment(1, 1, 'pending', 'pondering the task'), kind: 'thought', message_id: 'msg_thought' });
  await receive(store, { ...segment(1, 1, 'pending', JSON.stringify({ sessionUpdate: 'plan', entries: [{ content: 'read code', status: 'completed' }, { content: 'write fix', status: 'pending' }] })), kind: 'plan', message_id: 'msg_plan' });
  await receive(store, segment(1, 1, 'pending', 'visible text'));
  const live = q(dom, 'conversation-agent-output-live-ham-epoch-1')!;
  const thought = q(dom, 'conversation-agent-output-ham-epoch-1-thought')!;
  const plan = q(dom, 'conversation-agent-output-ham-epoch-1-plan')!;
  assert.match(thought.className, /italic/);
  assert.match(thought.textContent!, /pondering the task/);
  assert.match(plan.textContent!, /☑read code/);
  assert.match(plan.textContent!, /☐write fix/);
  const text = live.textContent!;
  assert.ok(text.indexOf('read code') < text.indexOf('pondering') && text.indexOf('pondering') < text.indexOf('visible text'));
  // A codex-shaped plan renders too; the summary line prefers assistant text.
  await receive(store, { ...segment(1, 2, 'complete', JSON.stringify({ plan: [{ step: 'ship it', status: 'inProgress' }] })), kind: 'plan', message_id: 'msg_plan' });
  const summary = q(dom, 'conversation-agent-output-summary-ham-epoch-1')!;
  assert.match(summary.textContent!, /visible text/);
  await act(async () => { summary.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true })); });
  assert.match(q(dom, 'conversation-agent-output-ham-epoch-1-plan')!.textContent!, /◐ship it/);
  await act(async () => root.unmount());
}));
