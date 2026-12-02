// Browser-only fixture: the real attention deck showing an automation delivery
// alert (F3) as the hub serves it in the light view. ?start=0 serves the alert
// without Start agent (its target is running or gone); ?theme=light.
// POST /cards/<id>/accept is recorded on window.__accepts. No request leaves the page.
import React from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi } from '../../src/ui/api/heimdallApi';
import { AttentionDeck } from '../../src/ui/components/attention/AttentionDeck';
import '../../src/ui/styles.css';

const params = new URLSearchParams(location.search);
const startable = params.get('start') !== '0';
if (params.get('theme') === 'light') document.documentElement.dataset.theme = 'default-light';

const modules = import.meta.glob('../../src/ui/store/*Slice.ts', { eager: true }) as Record<string, any>;
const slice = (file: string) => modules[`../../src/ui/store/${file}.ts`].default;
// The same store shape as tests/fixtures/agent-settings-panel.tsx.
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

const since = new Date(Date.now() - 42 * 60000).toISOString().replace(/\.\d{3}Z$/, 'Z');
const alert = {
  card_id: 'crd_automation_act_nightly_inst_night', kind: 'automation', provider: 'automation_delivery', reason: 'automation_failed', urgency: 'error', status: 'pending',
  attention_since: since, type: 'fix', headline: 'Automation "Nightly triage" failed for Night bot #1',
  gist: ['The target agent did not pick up the prompt', startable ? 'Start the agent, or open the automation to check its target.' : 'Open the automation to check its target.', 'This clears when a run is delivered.'],
  title: 'Automation "Nightly triage" failed for Night bot #1', rationale: 'The target agent did not pick up the prompt',
  primary_op: startable ? 'agent.start' : null, operations: startable ? [{ op: 'agent.start', label: 'Start agent' }] : [],
  details: {}, action_refs: { action_id: 'act_nightly', agent_instance_id: 'inst_night' },
  context: { chain_title: '', agent_name: 'Night bot #1', project_name: '' }, request_key: 'k1',
};
const accepts: string[] = [];
(window as any).__accepts = accepts;

window.fetch = async (input: any, init: any = {}) => {
  const url = new URL(String(input?.url ?? input), location.origin);
  const json = (data: any, status = 200) => new Response(JSON.stringify({ data }), { status, headers: { 'content-type': 'application/json' } });
  if (url.pathname.endsWith('/accept')) { accepts.push(url.pathname); return json({ card: { ...alert, status: 'accepted' } }); }
  if (url.pathname.endsWith('/attention')) {
    const kind = url.searchParams.get('kind');
    const counts = { total: 1, older: 0, message: 0, task: 0, memory: 0, approval: 0, automation: 1, snoozed: 0, agent_blocker: 0 };
    return json({ since: '24h', counts, items: !kind || kind === 'automation' ? [alert] : [], next_cursor: '', restart_required: false });
  }
  return json([]);
};

createRoot(document.getElementById('root')!).render(
  <Provider store={store}>
    <AttentionDeck open onClose={() => {}} range="24h" onRangeChange={() => {}} />
  </Provider>,
);
