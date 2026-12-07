// Isolated UI fixture for Provider Groups (REQ-PG-6). Every API below is in memory.
// ?view=settings | editor | picker | running renders the four mockup states.
import React from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { Text } from '@ui';
import { SettingsModal } from '../../src/ui/components/settings/SettingsModal';
import { RuntimeMenu } from '../../src/ui/components/chat/launcher/RuntimeMenu';
import { ModelSection } from '../../src/ui/components/agentSettings/ModelSection';
import { MessageComposerActions } from '../../src/ui/components/chat/MessageComposer';
import { ProviderGroupRunNotice, ProviderGroupRunSummary } from '../../src/ui/components/providers/ProviderGroupStatus';
import { heimdallApi } from '../../src/ui/api/heimdallApi';
import '../../src/ui/styles.css';

const view = new URLSearchParams(location.search).get('view') || 'settings';
const entry = (position: number, provider: string, model = '') => ({ position, provider, provider_profile: '', model, transport: '' as const });
const groups = [
  { provider_group_id: 'pg_fast', name: 'Fast coding', description: '', strategy: 'ordered' as const, revision: 2,
    entries: [entry(0, 'claude', 'sonnet-4.5'), entry(1, 'codex', 'gpt-5'), entry(2, 'grok', 'grok-4')], created_at: '', updated_at: '' },
  { provider_group_id: 'pg_cheap', name: 'Cheap reviews', description: '', strategy: 'round_robin' as const, revision: 1,
    entries: [entry(0, 'antigravity', 'gemini-3'), entry(1, 'grok', 'grok-4')], created_at: '', updated_at: '' },
];
const providerRows = [
  { provider: 'claude', profile_id: 'claude', display_name: 'Claude Code', catalog_state: 'active', state: 'present', models: [{ model_id: 'sonnet-4.5' }, { model_id: 'opus-4.5' }] },
  { provider: 'codex', profile_id: 'codex', display_name: 'Codex', catalog_state: 'active', state: 'present', models: [{ model_id: 'gpt-5' }, { model_id: 'gpt-5-codex' }] },
  { provider: 'grok', profile_id: 'grok', display_name: 'Grok', catalog_state: 'active', state: 'present', models: [{ model_id: 'grok-4' }] },
  { provider: 'antigravity', profile_id: 'antigravity', display_name: 'Antigravity', catalog_state: 'active', state: 'present', models: [{ model_id: 'gemini-3' }] },
];
const preview = (groupId: string) => groupId === 'pg_fast'
  ? { provider_group_id: groupId, bridge_id: 'brg_tower', strategy: 'ordered',
      selected: { position: 0, provider: 'claude', provider_profile: '', model: 'sonnet-4.5', entry_model: 'sonnet-4.5', transport: 'acp', transport_source: 'catalog', acp_fallback: false },
      skipped: [{ position: 1, reason: 'cooling_down', cause: 'quota_exhausted' }] }
  : { provider_group_id: groupId, bridge_id: 'brg_tower', strategy: 'round_robin',
      selected: { position: 0, provider: 'antigravity', provider_profile: '', model: 'gemini-3', entry_model: 'gemini-3', transport: 'acp', transport_source: 'catalog', acp_fallback: false }, skipped: [] };
window.fetch = async (input, init = {}) => {
  const url = String(input); const method = init.method || 'GET';
  const json = (data: any) => Response.json({ data });
  if (url.includes('/providers/') && url.includes('/icon')) return new Response('', { status: 404 });
  if (url.endsWith('/provider-groups') && method === 'GET') return json({ provider_groups: view === 'empty' ? [] : groups });
  if (url.includes('/resolve-preview')) return json(preview(url.split('/provider-groups/')[1].split('/')[0]));
  if (url.endsWith('/bridges')) return json({ bridges: [{ bridge_id: 'brg_tower', label: 'tower-01', status: 'online', runtime_connected: true }] });
  if (url.includes('/provider-status') || url.includes('/provider-profiles')) return json({ providers: providerRows, profiles: providerRows, extension_commands: [] });
  if (url.endsWith('/experiments')) return json({ flags: [] });
  if (url.endsWith('/me')) return json({ user_id: 'usr_fixture', display_name: 'Tanmay' });
  return json({});
};
const store = configureStore({ reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer }, middleware: (g) => g().concat(heimdallApi.middleware) });
const capabilities = providerRows.slice(0, 3).concat(providerRows[3]).map((r) => ({ provider: r.provider, label: r.display_name, models: r.models.map((m) => m.model_id) }));
const agentProviders = providerRows.map((r) => ({ id: r.provider, provider: r.provider, label: r.display_name, installed: true, disabledOnBridge: false, version: '', models: r.models.map((m) => m.model_id), acp: null, checkedAt: null }));
const running = { agent_id: 'agt_soloist', bridge_id: 'brg_tower', provider: 'claude', provider_profile: 'claude', model: 'sonnet-4.5', runtime_transport: 'acp', provider_group_id: 'pg_fast' };

function Picker() {
  const [selection, setSelection] = React.useState<any>({ provider: 'claude', model: 'sonnet-4.5', providerGroupId: 'pg_fast', providerGroupStrategy: '' });
  const [open, setOpen] = React.useState(true);
  return (
    <div className="flex min-h-screen items-end justify-center bg-canvas p-4 pb-24">
      <div className="w-full max-w-[640px] rounded-[var(--radius-xl)] border border-subtle bg-surface-raised p-4">
        <Text role="body" tone="muted">Ask the fleet…</Text>
        <div className="mt-3 flex">
          <RuntimeMenu capabilities={capabilities as any} bridgeLabel="tower-01" selection={selection} onChange={setSelection}
            groups={groups} open={open} onOpenChange={setOpen} side="top" align="start" />
        </div>
      </div>
    </div>
  );
}

function Running() {
  return (
    <div className="flex min-h-screen justify-center bg-canvas p-4">
      <div className="flex w-full max-w-[420px] flex-col gap-4 rounded-[var(--radius-lg)] border border-subtle bg-surface p-4">
        <Text as="h2" role="heading">soloist #72</Text>
        <ModelSection providers={agentProviders} loaded selectedProvider="claude" selectedModel="sonnet-4.5" bridgeLabel="tower-01"
          onSelectProvider={() => {}} onSelectModel={() => {}} onRefresh={() => {}} refreshing={false} checkedAt={null}
          groups={groups} selectedGroupId="pg_fast" selectedGroupStrategy="" onSelectGroup={() => {}} onSelectGroupStrategy={() => {}}
          groupNowOn={{ provider: 'claude', model: 'sonnet-4.5' }}
          groupNotice={<ProviderGroupRunNotice group={groups[0]} bridgeId="brg_tower" agentId="agt_soloist" active={{ provider: 'claude', model: 'sonnet-4.5', runtime_transport: 'acp' }} />} />
        <div className="flex flex-col gap-2 border-t border-subtle pt-4">
          <Text role="caption" tone="muted">Live instances row</Text>
          <div className="flex items-center gap-2 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 py-2">
            <Text role="body-sm" className="flex-1 truncate">soloist #72</Text>
            <ProviderGroupRunSummary instance={running} groups={groups} />
          </div>
          <Text role="caption" tone="muted">Composer model pill</Text>
          <div className="rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 pb-2">
            <MessageComposerActions debugPrefix="fixture" mobile={false} provider="claude" model="sonnet-4.5" groupName="Fast coding" failover
              onSettings={() => {}} sendDisabled />
          </div>
        </div>
      </div>
    </div>
  );
}

const root = createRoot(document.getElementById('root')!);
if (view === 'editor') location.hash = '#/settings/provider-groups?group=pg_fast';
root.render(<Provider store={store}>{view === 'picker' ? <Picker /> : view === 'running' ? <Running />
  : <SettingsModal open onOpenChange={() => {}} initialTab="provider-groups" user={{ display_name: 'Tanmay' }} />}</Provider>);
