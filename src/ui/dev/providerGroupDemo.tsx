/** Local evidence fixture for REQ-AGYQ-9: the real ProviderGroupStatus of the agent
 * panel over a fixed group and resolve-preview, with "Use this" on non-active rows
 * and "Retry now" on a cooling one. No backend or bridge. Not a build entry.
 * ?state=list (default) | pending (entry 2's restart in flight) | confirm (a turn
 * is running: the confirmation is open); ?touch=1 for the phone layout. */
import { useEffect } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { Text } from '@ui';
import { heimdallApi } from '../api/heimdallApi';
import type { ProviderGroup } from '../api/endpoints/providerGroups';
import { ProviderGroupStatus } from '../components/providers/ProviderGroupStatus';
import { providerDisplayName } from '../components/agentSettings/RuntimeSection';
import { applyThemeToDocument } from '../store/themeSlice';
import '../styles.css';

const params = new URLSearchParams(location.search);
const state = params.get('state') || 'list';
const touch = params.get('touch') === '1';

const group: ProviderGroup = {
  provider_group_id: 'pg_fixture', name: 'Everyday', description: '', strategy: 'ordered', revision: 1,
  entries: [
    { position: 0, provider: 'antigravity', provider_profile: '', model: 'gemini-3-pro', transport: 'acp' },
    { position: 1, provider: 'claude', provider_profile: '', model: 'opus', transport: '' },
    { position: 2, provider: 'codex', provider_profile: '', model: '', transport: '' },
  ],
  created_at: '', updated_at: '',
} as ProviderGroup;

// resolve-preview: entry 0 is paused on a quota, so the next launch would take entry 1.
const preview = {
  provider_group_id: 'pg_fixture', bridge_id: 'brg_fixture', strategy: 'ordered',
  selected: { position: 1, provider: 'claude', provider_profile: '', model: 'opus', entry_model: 'opus', transport: 'pty', transport_source: 'catalog', acp_fallback: false },
  skipped: [{ position: 0, reason: 'cooling_down', cause: 'quota_exhausted' }],
};
const realFetch = globalThis.fetch.bind(globalThis);
globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  const path = new URL(String(input), location.href).pathname;
  if (path.endsWith('/resolve-preview')) return new Response(JSON.stringify({ data: preview }), { status: 200, headers: { 'Content-Type': 'application/json' } });
  if (path.startsWith('/api/')) return new Promise<Response>(() => {}); // a pick never answers here
  return realFetch(input, init);
}) as typeof fetch;

function Demo() {
  useEffect(() => {
    if (state !== 'confirm') return;
    const timer = setTimeout(() => (document.querySelector('[data-debug-id="provider-group-entry-2-use"]') as HTMLElement | null)?.click(), 300);
    return () => clearTimeout(timer);
  }, []);
  return <main className="mx-auto flex min-h-screen max-w-md flex-col gap-3 bg-canvas p-3 text-primary sm:p-6">
    <Text as="h1" role="title">Agent panel · Model</Text>
    <ProviderGroupStatus
      group={group} bridgeId="brg_fixture" bridgeLabel="riverwood" agentId="agt_fixture"
      active={{ provider: 'claude', provider_profile: '', model: 'opus', runtime_transport: 'pty' }}
      providerLabel={providerDisplayName} touch={touch}
      onUseEntry={() => {}}
      useEntryDisabled={state === 'pending'}
      useEntryPending={state === 'pending' ? 2 : -1}
      confirmUseEntry={state === 'confirm'}
    />
  </main>;
}

applyThemeToDocument('default-dark');
const store = configureStore({ reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer },
  middleware: (g) => g({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware) });
createRoot(document.getElementById('root')!).render(<Provider store={store}><Demo /></Provider>);
