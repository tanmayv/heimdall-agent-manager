// Settings › Integrations "AI connections": how to connect an AI client to this
// Hub's MCP server, and the connections already made (Disconnect, permissions,
// key delivery). MCP connections are part of the Hobbyist plan: a free account
// sees an upgrade prompt instead of the instructions, and keeps its existing
// connections listed and revocable (the hub refuses new grants and tool calls).

import React, { useEffect, useState, useSyncExternalStore } from 'react';
import { Alert, Button, ButtonLink, Panel, Tab, Tabs, TabsList, TabsPanel, Text, Toggle } from '@ui';
import { disconnectMcpConnection, fetchMcpConnections, type McpConnection } from '../../api/endpoints/mcp';
import { accountBillingApi } from '../../api/endpoints/accountBilling';
import { apiUrl } from '../../api/cookieFetch';
import { useSelector } from 'react-redux';
import { selectDeviceVault } from '../../store/deviceVaultSlice';
import { refreshConnectorEpochs } from '../../services/deviceVault';
import { isMcpWorkerEnabled, subscribeMcpWorker, setMcpWorkerEnabled } from '../../services/mcpWorker';
import { mcpScopeLabels } from '../../utils/mcpCapabilities';
import type { SettingsUser } from './SettingsModal';

export const MCP_UPGRADE_HREF = '#/settings/account';
export const MCP_PLAN_COPY = {
  title: 'AI connections are part of the Hobbyist plan',
  body: 'Upgrade to connect Claude, ChatGPT or another AI client to your chains and tasks. Connections you already made stay listed below, and you can still disconnect them.',
};

export type McpClient = 'claude' | 'chatgpt' | 'other';
/** Where each client keeps custom MCP connectors (December 2026 menus). */
export const MCP_CLIENT_STEPS: { value: McpClient; label: string; steps: string[] }[] = [
  { value: 'claude', label: 'Claude', steps: [
    'In Claude (web or desktop), open Settings › Connectors and choose Add custom connector.',
    'Paste the server URL above and choose Add, then Connect.',
    'Sign in to Ninjy if asked, choose what the connector may do on the consent page, and approve.',
  ] },
  { value: 'chatgpt', label: 'ChatGPT', steps: [
    'In ChatGPT, open Settings › Apps & Connectors › Advanced settings and turn on Developer mode.',
    'Choose Create, paste the server URL above, and pick OAuth for authentication.',
    'Sign in to Ninjy if asked, choose what the connector may do on the consent page, and approve.',
  ] },
  { value: 'other', label: 'Other clients', steps: [
    'Add a remote MCP server (Streamable HTTP) with the server URL above.',
    'Leave the client ID empty: the client registers itself and signs in with OAuth.',
    'Sign in to Ninjy if asked, choose what the client may do on the consent page, and approve.',
  ] },
];

/** The MCP server URL clients connect to: the same origin the API uses. */
export function mcpServerUrl(href: string = window.location.href): string {
  return new URL(apiUrl('/api/v1/mcp'), href).href;
}

function ServerUrl({ url }: { url: string }) {
  const [copied, setCopied] = useState(false);
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(url);
      setCopied(true);
      window.setTimeout(() => setCopied(false), 2000);
    } catch { /* The URL stays selectable. */ }
  };
  return <Panel padding="sm" tone="sunken" className="flex items-start gap-2">
    <Text as="code" role="code-sm" data-debug-id="settings-mcp-url" className="min-w-0 flex-1 select-all break-all">{url}</Text>
    <Button size="sm" variant="secondary" data-debug-id="settings-mcp-url-copy" onClick={() => void copy()}>{copied ? 'Copied' : 'Copy'}</Button>
  </Panel>;
}

export function McpConnectInstructions({ url, initialClient = 'claude' }: { url: string; initialClient?: McpClient }) {
  const [client, setClient] = useState<McpClient>(initialClient);
  return <Panel className="space-y-3" data-debug-id="settings-mcp-instructions">
    <div>
      <Text as="h3" role="title">Connect an AI client</Text>
      <Text as="p" role="body-sm" tone="muted" className="mt-1">Add Ninjy as a connector in your AI client with this server URL. You approve each connection here on an approved, unlocked device.</Text>
    </div>
    <ServerUrl url={url} />
    <Tabs value={client} onChange={(value) => setClient(value as McpClient)}>
      <TabsList label="AI client">
        {MCP_CLIENT_STEPS.map((c) => <Tab key={c.value} value={c.value} data-debug-id={`settings-mcp-tab-${c.value}`}>{c.label}</Tab>)}
      </TabsList>
      {MCP_CLIENT_STEPS.map((c) => <TabsPanel key={c.value} value={c.value} className="pt-3">
        <ol className="list-decimal space-y-1 pl-5" data-debug-id={`settings-mcp-steps-${c.value}`}>
          {c.steps.map((step) => <li key={step}><Text as="span" role="body-sm">{step}</Text></li>)}
        </ol>
      </TabsPanel>)}
    </Tabs>
    <Text as="p" role="caption" tone="muted">The consent page starts at read-only access; you choose what else to allow. Results stay end-to-end encrypted unless you allow hosted decryption for a connection.</Text>
  </Panel>;
}

export interface McpConnectionsViewProps {
  rows: McpConnection[];
  /** false only when the hub says the plan excludes MCP; unknown counts as allowed. */
  planAllowed: boolean;
  url: string;
  busy: string;
  error: string;
  deliveryError?: string;
  workerEnabled: boolean;
  onDisconnect: (grant: string) => void;
  onWorkerChange: (checked: boolean) => void;
  onRefreshKeys: () => void;
}

export function McpConnectionsView(p: McpConnectionsViewProps) {
  const active = p.rows.filter((r) => !r.revoked);
  return <section className="mt-6 space-y-3" data-debug-id="settings-mcp-connections" data-state={p.planAllowed ? 'allowed' : 'plan_required'}>
    <Text as="h2" role="heading">AI connections</Text>
    {p.planAllowed
      ? <McpConnectInstructions url={p.url} />
      : <div data-debug-id="settings-mcp-plan" className="space-y-3">
          <Alert tone="info" title={MCP_PLAN_COPY.title}>{MCP_PLAN_COPY.body}</Alert>
          <ButtonLink variant="primary" href={MCP_UPGRADE_HREF} data-debug-id="settings-mcp-upgrade">Upgrade to Hobbyist</ButtonLink>
        </div>}
    {(p.planAllowed || active.length > 0) && <Panel className="space-y-2">
      <div className="flex items-center justify-between gap-3">
        <Text as="span" role="body-sm">Allow this tab to decrypt AI requests</Text>
        <Toggle data-debug-id="settings-mcp-worker" aria-label="Allow this tab to decrypt AI requests" checked={p.workerEnabled} disabled={!!p.busy} onChange={p.onWorkerChange} />
      </div>
      <Text as="p" role="caption" tone="muted">For approved connections using device decryption. Applies to this tab while unlocked; stops on lock, sign-out or connection loss.</Text>
    </Panel>}
    {active.length > 0 && <Text as="p" role="body-sm" tone="muted" data-debug-id="settings-mcp-disconnect-hint">Disconnect here to stop a connection's access. Removing the connector in your AI client may leave its Ninjy access active.</Text>}
    {active.map((row) => <Panel key={row.grant} className="space-y-2">
      <Text as="h3" role="title">{row.client}</Text>
      <Text as="p" role="body-sm" tone="muted">{row.mode === 'hosted' ? 'Hosted decryption allowed' : 'An approved device decrypts results'}</Text>
      <ConnectionPermissions grant={row.grant} scope={row.scope} />
      <Button data-debug-id={`settings-mcp-disconnect-${row.grant}`} variant="danger" loading={p.busy === row.grant} disabled={!!p.busy} onClick={() => p.onDisconnect(row.grant)}>Disconnect</Button>
    </Panel>)}
    {!active.length && <Text as="p" role="body-sm" tone="muted" data-debug-id="settings-mcp-empty">No active connections.</Text>}
    {active.length > 0 && <Text as="p" role="caption" tone="muted" data-debug-id="settings-mcp-permissions-hint">To add permissions, Disconnect and reconnect the connector, then choose them on the consent page.</Text>}
    {active.some((r) => r.mode === 'hosted') && <Button data-debug-id="settings-mcp-deliver-keys" variant="secondary" disabled={!!p.busy} onClick={p.onRefreshKeys}>Refresh decryption keys</Button>}
    {p.deliveryError && <Alert tone="warning" title="Key delivery needed">{p.deliveryError}</Alert>}
    {p.error && <Alert tone="danger" data-debug-id="settings-mcp-error">{p.error}</Alert>}
  </section>;
}

export function McpConnections({ user }: { user?: SettingsUser | null } = {}) {
  const deliveryError = useSelector(selectDeviceVault).mcpKeyDeliveryError;
  const [rows, setRows] = useState<McpConnection[]>([]);
  const [busy, setBusy] = useState('');
  const [error, setError] = useState('');
  const [available, setAvailable] = useState(false);
  const workerEnabled = useSyncExternalStore(subscribeMcpWorker, isMcpWorkerEnabled, () => false);
  // The shell already loads the account's billing; an unknown plan (loading, or a
  // hub without billing) shows the instructions, and the hub stays authoritative.
  const billing = accountBillingApi.endpoints.getAccountBilling.useQueryState(user?.user_id || '', { skip: !user?.user_id });
  const planAllowed = billing.data?.entitlements?.mcp_enabled !== false;
  useEffect(() => {
    let active = true;
    fetchMcpConnections().then((data) => { if (active) { setRows(data); setAvailable(true); } }).catch(() => { /* Optional feature absent on ordinary Hubs. */ });
    return () => { active = false; };
  }, []);
  if (!available) return null;
  async function disconnect(grant: string) {
    setBusy(grant); setError('');
    try { await disconnectMcpConnection(grant); setRows(await fetchMcpConnections()); }
    catch { setError('Could not disconnect. Try again.'); }
    finally { setBusy(''); }
  }
  return <McpConnectionsView
    rows={rows} planAllowed={planAllowed} url={mcpServerUrl()} busy={busy} error={error} deliveryError={deliveryError} workerEnabled={workerEnabled}
    onDisconnect={(grant) => void disconnect(grant)}
    onWorkerChange={async (checked) => { setBusy('worker'); setError(''); try { await setMcpWorkerEnabled(checked); } catch { setError('Could not enable this tab. Unlock the vault and try again.'); } finally { setBusy(''); } }}
    onRefreshKeys={async () => { setBusy('delivery'); try { await refreshConnectorEpochs(); } finally { setBusy(''); } }}
  />;
}

export function ConnectionPermissions({ grant, scope }: { grant: string; scope?: string }) {
  const labels = mcpScopeLabels(scope);
  if (!labels.length) return <Text as="p" role="caption" tone="muted">This hub doesn't report permissions.</Text>;
  return <div data-debug-id={`settings-mcp-permissions-${grant}`}>
    <Text as="p" role="label">Permissions</Text>
    <ul className="list-disc space-y-0.5 pl-5">
      {labels.map((label) => <li key={label}><Text as="span" role="body-sm">{label}</Text></li>)}
    </ul>
  </div>;
}
