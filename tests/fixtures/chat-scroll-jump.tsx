/** RCA repro fixture (cdl_chat_scroll_rca): the real ChatMessageList with pinOnSend, a
 * 30-row conversation holding multi-question forms, and hooks the browser check drives:
 * send an optimistic row, simulate the newest-page refetch that follows a send, and grow
 * a block above the pinned row. No backend. Not a build entry. */
import { useState } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import ChatMessageList from '../../src/ui/components/chat/ChatMessageList';
import type { ChatMessage } from '../../src/ui/components/chat/types';
import type { QuestionGroup } from '../../src/ui/components/chat/multiQuestion';
import vaultReducer, { keyringInstalled } from '../../src/ui/store/vaultSlice';
import { setActiveVaultKey } from '../../src/ui/utils/vaultCrypto';
import { applyThemeToDocument } from '../../src/ui/store/themeSlice';
import '../../src/ui/styles.css';

const cid = 'chat_scroll_jump_fixture';
const group = (n: number): QuestionGroup => ({ version: 1, questions: [
  { id: 'target', text: `Q${n}: where should the release go?`, options: [{ id: 'staging', label: 'Staging' }, { id: 'production', label: 'Production' }, { id: 'both', label: 'Both, staged' }] },
  { id: 'checks', text: `Q${n}: which checks should run?`, selection_mode: 'multiple', options: [{ id: 'smoke', label: 'Smoke tests' }, { id: 'integration', label: 'Integration tests' }] },
] });
const lorem = 'The bridge restarted the PTY host and re-attached every hosted agent; the scheduled wake then retried twice before the Hub marked the run as stuck. ';

function row(i: number, extra: Partial<ChatMessage> = {}): ChatMessage {
  const isUser = i % 2 === 1;
  return { key: `m${i}`, messageId: `m${i}`, body: isUser ? `User question ${i}` : `Agent answer ${i}. ${lorem.repeat(1 + (i % 3))}`,
    isUser, createdUnixMs: Date.UTC(2026, 11, 1, 10, i), deliveredUnixMs: 0, readUnixMs: 0, deliveryFailedUnixMs: 0, deliveryError: '',
    sending: false, authorLabel: isUser ? 'you' : 'agent', messageType: 'text', metadata: {}, isLatestMessage: false, ...extra } as ChatMessage;
}

async function main() {
  applyThemeToDocument('default-dark');
  const key = { userId: 'usr_fixture', vaultId: '7e57000000000001', currentEpoch: 1,
    keys: new Map([[1, await crypto.subtle.generateKey({ name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt'])]]) };
  setActiveVaultKey(key);
  // debugPrefix "thread", not "conversation-thread": that one also mounts SecureForms,
  // which needs the device-vault store this fixture does not model.
  const store = configureStore({ reducer: { vault: vaultReducer } });
  store.dispatch(keyringInstalled({ currentEpoch: 1 }));
  // Agent rows 20 and 26 are questionnaires (plain text; the decrypt step is async anyway).
  const initial = Array.from({ length: 30 }, (_, i) => (i === 20 || i === 26
    ? row(i, { messageType: 'multi_question', body: `Agent questionnaire ${i}`, metadata: { multi_question: group(i) } })
    : row(i)));
  const api: Record<string, unknown> = {};
  (window as any).__chat = api;

  function Demo() {
    const [messages, setMessages] = useState<ChatMessage[]>(initial);
    const [grow, setGrow] = useState<Record<string, number>>({});
    const [activityLines, setActivityLines] = useState(0);
    const [dockHeight, setDockHeight] = useState(88);
    // Optimistic send, keyed local_ like AgentChatPane's optimisticUserMessage.
    api.send = (body = 'Newly sent message') => setMessages((rows) => [...rows,
      row(rows.length, { key: `local_${rows.length}`, messageId: `local_${rows.length}`, body, isUser: true, sending: true })]);
    // The newest-page refetch after a send: every row is a new object parsed from JSON, so
    // metadata (and its multi_question group) gets a new identity with the same content.
    // Keys are kept, as AgentChatPane maps the echo to the optimistic row's key.
    api.refetch = () => setMessages((rows) => rows.map((r) => ({ ...r, metadata: JSON.parse(JSON.stringify(r.metadata)) })));
    // Control: new row objects, metadata identity kept.
    api.refetchStableMetadata = () => setMessages((rows) => rows.map((r) => ({ ...r })));
    // Late layout growth above the pinned row (image load, highlighting, chips).
    api.growAbove = (k: string, px: number) => setGrow((g) => ({ ...g, [k]: px }));
    // REQ-SCROLL-1b concurrent triggers. An agent reply appended below the sent row.
    api.reply = (body = `Agent reply. ${lorem.repeat(4)}`) => setMessages((rows) => [...rows,
      row(rows.length + 1, { key: `reply_${rows.length}`, messageId: `reply_${rows.length}`, body, isUser: false })]);
    // Tool-call events: tool_activity rows appended, and the live activity slot growing.
    api.toolEvent = () => {
      setMessages((rows) => [...rows, row(rows.length + 1, { key: `tool_${rows.length}`, messageId: `tool_${rows.length}`,
        body: `Tool call: shell run #${rows.length}`, isUser: false, messageType: 'tool_activity' })]);
      setActivityLines((n) => n + 3);
    };
    // Delivery status: the sent row turns Delivered (server id echo keeps the key), and
    // the queued tray / status strip above the composer changes the dock height.
    api.deliveryStatus = (dock = 180) => {
      setMessages((rows) => rows.map((r) => (r.messageId.startsWith('local_') ? { ...r, sending: false, deliveredUnixMs: Date.now() } : r)));
      setDockHeight(dock);
    };
    api.dock = (px: number) => setDockHeight(px);
    return <main className="flex h-screen min-h-0 flex-col bg-canvas text-primary">
      <ChatMessageList conversationKey={cid} messages={messages} debugPrefix="thread"
        onAnswerQuestions={async () => undefined} bottomInset={dockHeight}
        getDeliveryStatus={(m) => (m.deliveredUnixMs ? { glyph: '✓', label: 'Delivered', tone: 'text-muted' } : { glyph: '✓', label: 'Sent', tone: 'text-faint' })}
        agentActivity={activityLines ? <div data-debug-id="thread-live-activity">{Array.from({ length: activityLines }, (_, i) =>
          <p key={i} className="text-sm text-muted">Running tool step {i + 1}…</p>)}</div> : null}
        pinOnSend={(m) => m.messageId.startsWith('local_')}
        renderMessageBody={({ message }) => <div>
          <p className="whitespace-pre-wrap">{message.body}</p>
          {grow[message.key] ? <div data-debug-id={`grow-${message.key}`} style={{ height: grow[message.key] }} className="rounded bg-surface" /> : null}
        </div>} />
      <div data-debug-id="fixture-dock" style={{ position: 'fixed', left: 0, right: 0, bottom: 0, height: dockHeight }} className="border-t border-subtle bg-surface" />
    </main>;
  }
  createRoot(document.getElementById('root')!).render(<Provider store={store}><Demo /></Provider>);
}
void main();
