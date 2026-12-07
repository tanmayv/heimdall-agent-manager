/** Local evidence fixture for REQ-CITE-5: the real Recall list, notices and message
 * marker over fixed rows. No backend or bridge. Not a build entry. */
import type { ReactNode } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { Icon, Text } from '@ui';
import ChatMessageList from '../components/chat/ChatMessageList';
import type { ChatMessage } from '../components/chat/types';
import { RecallNotices, RecallSubjectList } from '../components/recall/RecallList';
import { MessageRecallMarker } from '../components/recall/MessageRecallMarker';
import { groupRecall, recallCitedLabel, type RecallCache, type RecallRow } from '../utils/recallCitationsModel';
import vaultReducer from '../store/vaultSlice';
import { applyThemeToDocument } from '../store/themeSlice';
import '../styles.css';

const TASK = 'task_18eee5328ee7b6eb';
const at = Date.UTC(2026, 11, 7, 7);
const r = (seq: number, kind: 'shown' | 'cited', item: string, title: string, extra: Partial<RecallRow> = {}): RecallRow => ({
  seq, at_ms: at + seq, kind, self_found: false, surface: 'task', subject_id: TASK, conversation_id: '', task_id: TASK,
  item_id: item, title, bridge_id: 'brg_fixture', ...extra,
});
const taskRows = [
  r(1, 'shown', 'task_18eee40405d9978b:2:decision:1', 'CITE-1: recall citations store'),
  r(2, 'shown', 'mem_18e0735c80c0f5a9', 'Write hermetic business tests'),
  r(3, 'shown', 'ktop_18ee96f4aabdab41', 'Task-chain search relay'),
  r(4, 'shown', 'task_18ee988ed49dd387', ''),
  r(5, 'cited', 'task_18eee40405d9978b', 'CITE-1: recall citations store'),
  r(6, 'cited', 'ktop_18ee96f4aabdab41', 'Task-chain search relay'),
  r(7, 'cited', 'mem_18eebebca8b41040', 'Release workflow needs publish_release=true', { self_found: true }),
];
const msgRows = [
  r(11, 'shown', 'task_18eee5329aa1eb6c', 'CITE-4: Recall section in task detail and chat', { surface: 'message', subject_id: 'msg_user_1', task_id: '', conversation_id: 'chat_fixture' }),
  r(12, 'shown', 'mem_18e0735c80c0f5a9', 'Write hermetic business tests', { surface: 'message', subject_id: 'msg_user_1', task_id: '', conversation_id: 'chat_fixture' }),
  r(13, 'cited', 'task_18eee5329aa1eb6c', 'CITE-4: Recall section in task detail and chat', { surface: 'message', subject_id: 'msg_user_1', task_id: '', conversation_id: 'chat_fixture' }),
];
const cache = (rows: RecallRow[], extra: Partial<RecallCache> = {}): RecallCache => ({ rows, cursors: {}, unavailable: {}, titlesAvailable: true, ...extra });
const task = groupRecall(taskRows).get(TASK)!;
const msg = groupRecall(msgRows).get('msg_user_1')!;
const messages: ChatMessage[] = [
  { key: 'u1', messageId: 'msg_user_1', body: 'How should the Recall section load its rows?', isUser: true, createdUnixMs: at, deliveredUnixMs: at, readUnixMs: 0,
    deliveryFailedUnixMs: 0, deliveryError: '', sending: false, authorLabel: 'you', messageType: 'text', metadata: {}, isLatestMessage: false } as ChatMessage,
  { key: 'a1', messageId: 'msg_agent_1', body: 'Incrementally after a cursor, as in task_18eee5329aa1eb6c.', isUser: false, createdUnixMs: at + 1, deliveredUnixMs: 0, readUnixMs: 0,
    deliveryFailedUnixMs: 0, deliveryError: '', sending: false, authorLabel: 'Agent', messageType: 'text', metadata: {}, isLatestMessage: true } as ChatMessage,
];

function Card({ title, children }: { title: string; children: ReactNode }) {
  return <section className="flex flex-col gap-2">
    <div className="flex min-h-11 items-center gap-2"><Icon name="chevron-down" size={14} className="text-muted" />
      <Text as="span" role="title" className="text-primary">Recall</Text><Text as="span" role="caption" tone="faint">{title}</Text></div>
    <div className="flex flex-col gap-2">{children}</div>
  </section>;
}

function Demo() {
  return <main className="mx-auto flex min-h-screen max-w-3xl flex-col gap-6 bg-canvas p-3 text-primary sm:p-6">
    <Text as="h1" role="title">Task detail</Text>
    <Card title={recallCitedLabel(task)}><RecallSubjectList subject={task} debugPrefix="recall-demo-task" /></Card>
    <Card title="vault locked, bridge offline">
      <RecallNotices data={cache([r(1, 'shown', 'mem_x', '')], { titlesAvailable: false, unavailable: { brg_b: 'bridge_offline' } })} debugPrefix="recall-demo-states" />
    </Card>
    <Text as="h1" role="title">Chat</Text>
    <ChatMessageList conversationKey="chat_fixture" messages={messages} debugPrefix="recall-demo-chat"
      renderMessageFooter={(m) => m.isUser ? <MessageRecallMarker subject={m.messageId === 'msg_user_1' ? msg : undefined} data={cache(msgRows)} debugPrefix="recall-demo-chat" /> : null}
      wrapperClassName="min-w-0" scrollClassName="space-y-4" />
    <Text as="p" role="caption" tone="faint">Marker opened:</Text>
    <div className="self-end w-[min(22rem,calc(100vw-2rem))] rounded-lg border border-subtle bg-surface-raised p-2 shadow-md">
      <RecallSubjectList subject={msg} debugPrefix="recall-demo-popover" />
    </div>
  </main>;
}

applyThemeToDocument('default-dark');
const store = configureStore({ reducer: { vault: vaultReducer } });
createRoot(document.getElementById('root')!).render(<Provider store={store}><Demo /></Provider>);
