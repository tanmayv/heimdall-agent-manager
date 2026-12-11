/** Local evidence fixture for REQ-SEARCH-PALETTE-UI-2: the real Cmd+K palette over
 * stubbed Hub search and a stubbed, really sealed bridge recall relay. No backend
 * or bridge. Not a build entry. Open /palette-demo.html?q=project&tab=all. */
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi } from '../api/heimdallApi';
import vaultReducer from '../store/vaultSlice';
import { applyThemeToDocument } from '../store/themeSlice';
import { AuthUserProvider } from '../components/auth/AuthUserContext';
import { CommandPalette } from '../components/ui/patterns/CommandPalette';
import { deriveTaskChainSearchKey, setActiveTaskChainSearchKey } from '../utils/taskChainSearchKey';
import { openTaskChainSearch, sealTaskChainSearch, taskChainSearchAad } from '../utils/taskChainSearch';
import '../styles.css';

const OWNER = 'user_demo';
const BRIDGE = 'brg_riverwood';
const ago = (h: number) => new Date(Date.now() - h * 3600_000).toISOString();
const SEARCH = { data: { groups: [
  { type: 'message', hits: [
    { id: 'msg_1', label: 'The project card should only show fields the list API returns', sublabel: 'Redesign list pages', route: '/conversations/inst_1', parent: null, preview: 'The project card should only show fields the list API returns', matched_field: 'body', conversation_position: 41, conversation_total: 120 },
    { id: 'msg_2', label: 'Can the project card show the default path on phones?', sublabel: 'Heimdall coordinator', route: '/conversations/inst_2', parent: null, preview: 'Can the project card show the default path on phones?', matched_field: 'body', conversation_position: 12, conversation_total: 64 },
  ] },
  { type: 'task', hits: [{ id: 'task_1', label: 'Card for the Projects page', sublabel: 'chain chain_1 · done', route: '/chains/chain_1/tasks/task_1', parent: { id: 'chain_1', type: 'task-chain' }, preview: 'Show repo, default path and bridge on each project card', matched_field: 'description' }] },
  { type: 'comment', hits: [{ id: 'cmt_1', label: 'Project description is not searched by the Hub', sublabel: 'reviewer', route: '/chains/chain_1/tasks/task_1', parent: { id: 'task_1', type: 'task' }, preview: 'Project description is not searched by the Hub, so filter on name only', matched_field: 'body' }] },
  { type: 'project', hits: [{ id: 'proj_ham', label: 'heimdall', sublabel: 'heimdall · git', route: '/settings/projects/proj_ham', parent: null, preview: 'project_heimdall', matched_field: 'id' }] },
  { type: 'memory', hits: [{ id: 'mem_1', label: 'Project paths live on the bridge', sublabel: 'fact · active', route: '/settings/memory?memory_id=mem_1', parent: null, preview: "A project's default path is per bridge, not global", matched_field: 'title' }] },
] }, page: { limit: 20, next_cursor: null, has_more: false } };
const RECALL = { items: [
  { source: { kind: 'decision', id: 'task_18f2a1c07d3e:1:decision:1', project_id: 'proj_ham', chain_id: 'chain_1', task_id: 'task_1', updated_at: ago(2) }, title: 'Cards show only fields the list API returns', excerpt: 'Each collection page has its own card, sized for what its list API returns, and filters only on fields that [project] API has.', score: 0.9 },
  { source: { kind: 'dead_end', id: 'task_18f2a1c07d3e:1:dead_end:1', project_id: 'proj_ham', chain_id: 'chain_1', task_id: 'task_1', updated_at: ago(3) }, title: 'Filter projects by description', excerpt: 'Hub project search matches name, slug, repo URL and VCS kind, not description, so a description-only word finds nothing.', score: 0.8 },
  { source: { kind: 'message', id: 'msg_2', project_id: '', chain_id: '', task_id: '', updated_at: ago(26), conversation_id: 'chat_2' }, title: 'You', excerpt: 'Can the project card show the default path instead of the repo URL on phones? The URL wraps badly.', score: 0.7 },
  { source: { kind: 'memory', id: 'mem_18e9d0b2f611', project_id: '', chain_id: '', task_id: '', updated_at: ago(140) }, title: 'Project paths live on the bridge', excerpt: "A project's default path is stored per bridge; the Hub keeps only the name, slug and repo.", score: 0.6 },
  { source: { kind: 'topic-section', id: 'ktop_1:section:2', project_id: '', chain_id: '', task_id: '', updated_at: ago(220) }, title: 'Projects › Paths and bridges', excerpt: 'How a project maps to a working directory on each bridge, and what happens when a bridge has no path for it.', score: 0.5 },
], warnings: ['semantic_unavailable'], mode: 'hybrid', model_fingerprint: 'fp', token_budget: 2048, estimated_tokens: 900 };

async function main() {
  const key = await deriveTaskChainSearchKey('11'.repeat(32), 1);
  setActiveTaskChainSearchKey(key);
  const json = (body: unknown) => new Response(JSON.stringify(body), { status: 200, headers: { 'Content-Type': 'application/json' } });
  window.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = new URL(String((input as any)?.url ?? input), location.href);
    if (url.pathname.endsWith('/search')) return json(SEARCH);
    if (url.pathname.endsWith('/bridges')) return json({ data: [{ bridge_id: BRIDGE, status: 'online', vault_status: 'unlocked', task_chain_search_ready: true }] });
    if (url.pathname.endsWith('/task-chains/search/relay')) {
      const req = JSON.parse(String(init?.body || '{}'));
      const plain = await openTaskChainSearch<any>(req.envelope, key, taskChainSearchAad(OWNER, req.bridge_id, req.request_id, 'request', req.expires_at_ms, 1));
      await new Promise((r) => setTimeout(r, 250));
      const response = { op: 'recall', request_id: req.request_id, bridge_id: req.bridge_id, bundle: RECALL };
      const envelope = await sealTaskChainSearch(response, key, taskChainSearchAad(OWNER, req.bridge_id, req.request_id, 'response', req.expires_at_ms, 1));
      void plain;
      return json({ data: { ok: true, envelope } });
    }
    return json({ data: {} });
  };
  applyThemeToDocument('default-dark');
  const store = configureStore({
    reducer: { vault: vaultReducer, [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (gdm) => gdm({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware),
  });
  const conversations = [{ projectId: 'proj_ham', projectName: 'heimdall', conversations: [
    { conversationId: 'chat_2', agentInstanceId: 'inst_2', title: 'Heimdall coordinator', agentName: 'coordinator', isCoordinator: true, runtimeStatus: 'running' },
  ] }];
  createRoot(document.getElementById('root')!).render(
    <Provider store={store}>
      <AuthUserProvider value={{ user_id: OWNER } as any}>
        <CommandPalette open onClose={() => {}} onNavigate={(r) => console.log('navigate', r)} conversationGroups={conversations} actionsEnabled />
      </AuthUserProvider>
    </Provider>,
  );
}
void main();
