import React from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi } from '../../src/ui/api/heimdallApi';
import { AttentionDeck } from '../../src/ui/components/attention/AttentionDeck';
import { keyringInstalled } from '../../src/ui/store/vaultSlice';
import { encryptVaultText, setActiveVaultKey } from '../../src/ui/utils/vaultCrypto';
import { importKeyring, serializeKeyringBytes } from '../../src/ui/utils/vaultKeyring';
import '../../src/ui/styles.css';

const modules = import.meta.glob('../../src/ui/store/*Slice.ts', { eager: true }) as Record<string, any>;
const slice = (file: string) => modules[`../../src/ui/store/${file}.ts`].default;
const reducers: any = {
  composerContext: slice('composerContextSlice'), chat: slice('chatSlice'), vault: slice('vaultSlice'), tasks: slice('taskSlice'),
  memory: slice('memorySlice'), projects: slice('projectSlice'), home: slice('homeSlice'), chainView: slice('chainViewSlice'),
  attention: slice('attentionSlice'), cards: slice('cardsSlice'), toasts: slice('toastSlice'), notifications: slice('notificationsSlice'),
  workspaceLayout: slice('workspaceLayoutSlice'), auxPanes: slice('auxPanesSlice'), workspaceChrome: slice('workspaceChromeSlice'),
  inputPreferences: slice('inputPreferencesSlice'), searchTitle: slice('searchTitleSlice'), agentActivity: slice('agentActivitySlice'),
  toolActivity: slice('toolActivitySlice'), deviceVault: slice('deviceVaultSlice'), shells: slice('shellSlice'), theme: slice('themeSlice'),
};
const store = configureStore({ reducer: { ...reducers, [heimdallApi.reducerPath]: heimdallApi.reducer },
  middleware: (g) => g({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware) });
const key = await importKeyring(serializeKeyringBytes({ userId: 'fixture', vaultId: '7e57000000000001',
  currentEpoch: 1, entries: [{ epoch: 1, key: new Uint8Array(32).fill(0x39) }] }));
const params = new URLSearchParams(location.search);
if (!params.has('locked')) {
  setActiveVaultKey(key);
  store.dispatch(keyringInstalled({ currentEpoch: 1 }));
}
const seal = (text: string) => encryptVaultText(text, key);
const header = (title: string) => seal(JSON.stringify({ title, pinned: false, last_updated: '', last_verified: '' }));
const section = (title: string, text: string) => seal(JSON.stringify({ title, last_updated: '', claims: [{ text, sources: [] }] }));
const row = async (action: string, slug: string, before: string, after: string, count: number, sections: string[] = []) => ({
  op: 'topic.batch-change', previous_header: before ? await header(before) : '',
  sealed_key: await seal(slug), section_count: count,
  write: { action, topic_id: before ? `ktop_${slug}` : '', project_id: '', template_id: '', expected_revision: before ? 2 : 0,
    header: await header(after), sections },
});
const operations = [
  await row('replace', 'release', 'How do we release?', 'How do we verify the canary before rollout?', 2,
    [await section('Before rollout', 'Check the canary health report.'), await section('After rollout', 'Compare error rates across regions.')]),
  await row('metadata', 'owners', 'Who owns the alerts?', 'Who owns production alerts?', 1),
  await row('create', 'freeze', '', 'When do we pause releases?', 0),
];
const now = new Date().toISOString();
const card = {
  card_id: 'crd_knowledge_batch', owner_user_id: 'fixture', project_id: '', status: 'pending',
  provider: 'knowledge_topic_change', title: 'Review changes to 3 knowledge topics',
  rationale: await seal('Refresh the release notes and add the freeze policy.'), operations,
  scope: 'project', confidence: 1, source_refs: [], created_at: now, updated_at: now,
};
const item = {
  card_id: card.card_id, kind: 'approval', provider: card.provider, reason: 'approval', status: card.status,
  attention_since: now, type: 'approval', headline: card.title, title: card.title, has_body: true, gist: [],
  details: {}, action_refs: {}, context: { chain_title: '', agent_name: '', project_name: '' }, request_key: 'batch-fixture',
};
const json = (data: unknown, status = 200) => new Response(JSON.stringify(data), { status, headers: { 'content-type': 'application/json' } });
window.fetch = async (input: any) => {
  const url = new URL(String(input?.url ?? input), location.origin);
  if (url.pathname.endsWith('/accept')) return json({ error: {
    code: 'conflict', message: 'No knowledge topic changes were applied. Review the topic errors and try again.',
    details: { kind: 'knowledge_topic_batch', topics: [{ index: 1, topic_id: 'ktop_owners', code: 'conflict',
      message: 'topic is archived or its revision changed', expected_revision: 2, current_revision: 3 }] },
  } }, 409);
  if (url.pathname.endsWith('/cards/' + card.card_id)) return json({ data: card });
  if (url.pathname.endsWith('/attention')) {
    const kind = url.searchParams.get('kind');
    return json({ data: { since: '24h', counts: { total: 1, older: 0, message: 0, task: 0, memory: 0, approval: 1, automation: 0, snoozed: 0, agent_blocker: 0 },
      items: !kind || kind === 'approval' ? [item] : [], next_cursor: '', restart_required: false } });
  }
  return json({ data: [] });
};

createRoot(document.getElementById('root')!).render(
  <Provider store={store}>
    <AttentionDeck open onClose={() => {}} range="24h" onRangeChange={() => {}} />
  </Provider>,
);
