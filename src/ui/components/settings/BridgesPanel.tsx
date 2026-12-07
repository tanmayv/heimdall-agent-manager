import { useEntitlements } from '../../hooks/useEntitlements';
import { useCallback, useEffect, useLayoutEffect, useMemo, useState } from 'react';
import {
  type Bridge,
  useBridgeProviderStatus,
  useListBridgesQuery,
  useRenameBridgeMutation,
  useRevokeBridgeMutation,
  useUninstallBridgeMutation,
  useUpdateBridgeTelemetryMutation,
} from '../../api/endpoints/bridgeSupport';
import { useFetchTelemetryDefaultEnabledQuery } from '../../api/endpoints/settings';
import { desktopCapabilities } from '../../bridge/desktopBridge';
import { buildRouteHash, getRoutePathname, getRouteSearch } from '../../utils/appLocation';
import { Alert, Button, FormField, Icon, Input, PageShell, Select, StatusPill, Text } from '@ui';
import type { Tone } from '@ui';
import ProviderIcon from '../providers/ProviderIcon';
import ProviderProfilesSurface from '../providers/ProviderProfilesSurface';
import ThisMachineCard from './ThisMachineCard';
import BridgeAutoUpdateToggle from './BridgeAutoUpdateToggle';
import BridgeSemanticSearch from './BridgeSemanticSearch';
import BridgeBrowserSettings from './BridgeBrowserSettings';
import BridgeRecentErrorsCard from './BridgeRecentErrorsCard';
import PendingEnrollmentsCard from './PendingEnrollmentsCard';
import BridgeUpdateSection from './BridgeUpdateSection';
import BridgeVaultKeyButton from './BridgeVaultKeyButton';
import { bridgeReady } from './bridgeEnrollment';
import { formatBridgeVersion, formatLatestVersion, getActiveTaskCount, isBridgeUpdating } from './bridgeUpdate';

const idOf = (bridge: Bridge) => String(bridge?.bridge_id || bridge?.bridgeId || bridge?.id || '');
const nameOf = (bridge: Bridge) => bridge.label || bridge.machine_hostname || bridge.hostname || idOf(bridge) || 'Bridge';
const hostOf = (bridge: Bridge) => bridge.machine_hostname || bridge.hostname || idOf(bridge);

function bridgeOnline(bridge: Bridge): boolean {
  const status = String(bridge?.status || bridge?.runtime_status || '').toLowerCase();
  return bridge.runtime_connected === true || status === 'online' || status === 'connected';
}

/** One status word per bridge, used on the list and the bridge page alike. */
function bridgeStatus(bridge: Bridge): { tone: Tone; label: string } {
  if (bridge.plan_disabled_at) return { tone: 'warning', label: 'Over plan limit' };
  if (isBridgeUpdating(bridge)) return { tone: 'info', label: 'Updating' };
  if (bridge.update_status === 'failed') return { tone: 'danger', label: 'Update failed' };
  if (!bridgeOnline(bridge)) return { tone: 'neutral', label: 'Offline' };
  if (bridge.update_available && bridge.update_artifact_available !== false) return { tone: 'warning', label: 'Update ready' };
  return { tone: 'success', label: 'Online' };
}

/** `?bridge=<id>` opens a bridge; old `/settings/providers/<id>` links land on the same page. */
function bridgeFromLocation(): string {
  const path = getRoutePathname();
  if (path.startsWith('/settings/providers/')) {
    const segment = path.slice('/settings/providers/'.length).split('/')[0];
    if (segment && segment !== 'new') { try { return decodeURIComponent(segment); } catch { return segment; } }
  }
  return new URLSearchParams(getRouteSearch()).get('bridge') || '';
}

function ProviderLogos({ bridge }: { bridge: Bridge }) {
  const { capabilities } = useBridgeProviderStatus(bridge);
  const providers = Array.from(new Set(capabilities.map((c) => c.provider)));
  return providers.length ? <span className="flex items-center gap-1.5">
    {providers.map((p) => <ProviderIcon key={p} provider={p} size={18} />)}
  </span> : null;
}

// Settings › Bridges: every machine that runs your agents, once. The list opens one
// page per bridge with its version and update, its provider profiles, vault key
// delivery, diagnostics, and rename / remove. The desktop app adds a "This machine"
// card; only it can uninstall (a live bridge uninstalls itself, an offline one is revoked).
export interface BridgeSettingsHeading { title: string; description: string; breadcrumb: string; focusKey: string }
export default function BridgesPanel({ bridgeId: routeBridgeId = '', onHeadingChange }: {
  bridgeId?: string;
  onHeadingChange?: (heading: BridgeSettingsHeading) => void;
} = {}) {
  const desktop = useMemo(() => desktopCapabilities(), []);
  const manager = desktop.bridgeManager;
  const [selectedId, setSelectedId] = useState(() => routeBridgeId || bridgeFromLocation());
  useEffect(() => {
    const changed = () => setSelectedId(bridgeFromLocation());
    window.addEventListener('hashchange', changed);
    return () => window.removeEventListener('hashchange', changed);
  }, []);
  const [localBridgeId, setLocalBridgeId] = useState('');
  const entitlements = useEntitlements();
  const bridgesQuery = useListBridgesQuery(undefined);
  const [renameBridge] = useRenameBridgeMutation();
  const [uninstallBridge] = useUninstallBridgeMutation();
  const [revokeBridge] = useRevokeBridgeMutation();
  const [updateBridgeTelemetry] = useUpdateBridgeTelemetryMutation();
  const globalTelemetry = useFetchTelemetryDefaultEnabledQuery().data?.enabled === true;
  const [renaming, setRenaming] = useState(false);
  const [renameValue, setRenameValue] = useState('');
  const [confirmRemove, setConfirmRemove] = useState(false);
  const [actionError, setActionError] = useState('');

  const refetchBridges = useCallback(() => { void bridgesQuery.refetch(); }, [bridgesQuery.refetch]);
  const bridges: Bridge[] = (bridgesQuery.data?.bridges || [])
    .filter((b: Bridge) => String(b?.status || b?.runtime_status || '').toLowerCase() !== 'revoked');
  const selected = bridges.find((b) => idOf(b) === selectedId);

  const open = (id: string) => {
    setSelectedId(id);
    setRenaming(false);
    setConfirmRemove(false);
    setActionError('');
    window.location.hash = buildRouteHash('/settings/bridges', id ? `bridge=${encodeURIComponent(id)}` : '');
  };

  async function saveRename(id: string) {
    const label = renameValue.trim();
    if (!label) return;
    try {
      await renameBridge({ bridgeId: id, label }).unwrap();
      setRenaming(false);
    } catch (err: any) {
      setActionError(String(err?.message || 'Rename failed'));
    }
  }

  async function remove(bridge: Bridge, id: string) {
    setActionError('');
    try {
      // An offline bridge cannot run its own uninstall: revoke it instead.
      if (bridgeOnline(bridge)) await uninstallBridge({ bridgeId: id, purge: true }).unwrap();
      else await revokeBridge({ bridgeId: id }).unwrap();
      open('');
    } catch (err: any) {
      setActionError(String(err?.error || err?.message || 'Could not remove the bridge'));
    }
  }

  async function setTelemetry(id: string, telemetry: 'inherit' | 'enabled' | 'disabled') {
    const willBeOff = telemetry === 'disabled' || (telemetry === 'inherit' && !globalTelemetry);
    if (willBeOff && !window.confirm('Turn off telemetry and delete stored metrics for this bridge?')) return;
    try {
      await updateBridgeTelemetry({ bridgeId: id, telemetry_enabled: telemetry }).unwrap();
    } catch (err: any) {
      setActionError(String(err?.message || 'Failed to update bridge telemetry preference'));
    }
  }

  const title = selected ? nameOf(selected) : selectedId || 'Bridges';
  const description = selected ? 'Version, providers and access for this bridge.'
    : selectedId ? 'This bridge is no longer available.'
    : 'The machines that run your agents.';
  useLayoutEffect(() => { onHeadingChange?.({ title, description, breadcrumb: selectedId ? 'Settings / Bridges' : '', focusKey: selectedId || 'overview' }); },
    [onHeadingChange, title, description, selectedId]);

  // Stays mounted while a bridge page is open, so its own flow keeps its state.
  const thisMachine = manager ? <div className={selectedId && selectedId !== localBridgeId ? 'hidden' : ''}>
    <ThisMachineCard manager={manager} onBridgeId={setLocalBridgeId} onSetupComplete={refetchBridges} onUpdate={open} />
  </div> : null;
  const list = (
    <>
      {desktop.legacyBridgeManager ? <div data-debug-id="settings-bridges-desktop-outdated" className="mt-3">
        <Alert tone="warning">This desktop app is too old to set up or manage this machine's bridge. Update the desktop app, or run ham-bridge on this machine.</Alert>
      </div> : null}
      <PendingEnrollmentsCard />
      <div data-debug-id="settings-bridges-list" className="mt-6">
        <div className="mb-2 flex flex-wrap items-baseline justify-between gap-2">
          <Text as="div" role="overline" tone="muted">Your bridges ({bridges.length})</Text>
          <Text as="span" role="caption" tone="muted" data-debug-id="settings-bridges-usage">
            {bridges.filter((b) => !b.plan_disabled_at).length} of {entitlements.max_bridges < 0 ? 'unlimited' : entitlements.max_bridges} enabled
          </Text>
        </div>
        {bridgesQuery.isFetching && bridges.length === 0 ? <Text role="body-sm" tone="muted">Loading bridges…</Text>
          : bridges.length === 0 ? <div data-debug-id="settings-bridges-empty" className="rounded-xl border border-dashed border-subtle p-4 text-center text-sm text-muted">No bridges yet.</div>
          : <div className="grid grid-cols-1 gap-2">
            {bridges.map((bridge) => {
              const id = idOf(bridge);
              const status = bridgeStatus(bridge);
              return <button key={id} type="button" data-debug-id={`settings-bridge-card-${id}`} onClick={() => open(id)}
                className="flex min-w-0 items-center gap-3 rounded-xl border border-subtle bg-surface px-4 py-3 text-left transition-colors hover:bg-surface-raised focus-visible:outline-none focus-visible:shadow-focus">
                <span className="min-w-0 flex-1">
                  <Text as="span" role="title" className="block truncate">{nameOf(bridge)}{localBridgeId === id ? <Text as="span" role="caption" tone="muted"> · this machine</Text> : null}</Text>
                  <Text as="span" role="code-sm" tone="muted" className="block truncate">{hostOf(bridge)}</Text>
                </span>
                <ProviderLogos bridge={bridge} />
                <StatusPill tone={status.tone}>{status.label}</StatusPill>
                <Icon name="chevron-right" size="sm" className="text-muted" />
              </button>;
            })}
          </div>}
      </div>
    </>
  );

  const detail = (bridge: Bridge) => {
    const id = idOf(bridge);
    const status = bridgeStatus(bridge);
    const online = bridgeOnline(bridge);
    const local = id === localBridgeId;
    const telemetry = (bridge.telemetry_enabled || 'inherit') as 'inherit' | 'enabled' | 'disabled';
    const facts = [
      [bridge.machine_os || bridge.os, bridge.machine_arch || bridge.arch].filter(Boolean).join(' · '),
      bridge.target ? `target ${bridge.target}` : '',
      `${getActiveTaskCount(bridge)} active agents`,
      bridge.last_seen_at ? `last seen ${new Date(bridge.last_seen_at).toLocaleString()}` : '',
    ].filter(Boolean);
    return (
      <div key={id} data-debug-id={`settings-bridge-row-${id}`} className="min-w-0 space-y-8">
        <header className="min-w-0 space-y-1">
          <div className="flex flex-wrap items-center gap-2">
            {renaming ? <>
              <Input data-debug-id={`settings-bridge-rename-input-${id}`} value={renameValue} onChange={setRenameValue} size="sm" className="min-w-0 flex-1" autoFocus aria-label="Bridge name" />
              <Button variant="primary" size="sm" data-debug-id={`settings-bridge-rename-save-${id}`} onClick={() => void saveRename(id)}>Save</Button>
              <Button variant="ghost" size="sm" data-debug-id={`settings-bridge-rename-cancel-${id}`} onClick={() => setRenaming(false)}>Cancel</Button>
            </> : <>
              <Text as="h2" role="heading" className="min-w-0 truncate">{nameOf(bridge)}</Text>
              <StatusPill data-debug-id={`settings-bridge-status-${id}`} tone={status.tone}>{status.label}</StatusPill>
            </>}
          </div>
          <Text role="code-sm" tone="muted">{hostOf(bridge)}</Text>
          {bridge.plan_disabled_at ? <a href="#/settings/account" data-debug-id={`settings-bridge-plan-upgrade-${id}`} className="text-sm text-accent underline">Upgrade your plan to enable it</a> : null}
        </header>

        <BridgeUpdateSection key={id} bridge={bridge} id={id} ready={bridgeReady(bridge)} />

        <section className="space-y-3" aria-labelledby={`bridge-providers-${id}`}>
          <Text as="h2" role="heading" id={`bridge-providers-${id}`}>Providers</Text>
          <ProviderProfilesSurface key={id} bridge={bridge} />
        </section>

        <section className="space-y-3" aria-labelledby={`bridge-access-${id}`}>
          <Text as="h2" role="heading" id={`bridge-access-${id}`}>Access</Text>
          <BridgeVaultKeyButton bridgeId={id} />
        </section>

        <details data-debug-id={`settings-bridge-diagnostics-${id}`} className="group rounded-xl border border-subtle bg-surface">
          <summary className="cursor-pointer list-none px-4 py-3 text-sm font-medium text-primary">Diagnostics</summary>
          <div className="space-y-4 border-t border-subtle p-4">
            <Text role="body-sm" tone="muted">{facts.join(' · ')}</Text>
            {bridge.latest_version && bridge.latest_source ? <Text role="caption" tone="muted">Catalog: {formatLatestVersion(bridge)} ({bridge.latest_source})</Text> : null}
            {bridge.update_warning ? <Text role="caption" tone="warning">{bridge.update_warning}</Text> : null}
            {bridge.update_fallback_reason ? <Text role="caption" tone="muted">Release lookup: {bridge.update_fallback_reason}</Text> : null}
            <BridgeAutoUpdateToggle bridgeId={id} online={online} />
            <FormField label="Telemetry">
              <Select aria-label="Telemetry" data-debug-id={`settings-bridge-telemetry-${id}`} value={telemetry} onChange={(value) => void setTelemetry(id, value as typeof telemetry)}>
                <option value="inherit">Same as account ({globalTelemetry ? 'on' : 'off'})</option>
                <option value="enabled">On</option>
                <option value="disabled">Off</option>
              </Select>
            </FormField>
            <BridgeSemanticSearch bridgeId={id} bridge={bridge} online={online} thisMachine={local} />
            <BridgeBrowserSettings bridgeId={id} bridge={bridge} online={online} />
            <BridgeRecentErrorsCard bridgeId={id} />
            <Text role="caption" tone="muted">Bridge {id} · {formatBridgeVersion(bridge) || 'unknown version'}</Text>
          </div>
        </details>

        {confirmRemove ? (
          <Alert tone="danger" title={online ? `Uninstall ${nameOf(bridge)}?` : `Revoke ${nameOf(bridge)}?`}>
            {online ? 'The bridge uninstalls itself and wipes its secrets on that machine.' : 'The bridge is offline, so it is revoked on the Hub instead.'}
            <div className="mt-3 flex flex-wrap gap-2">
              <Button variant="danger" size="sm" data-debug-id={`settings-bridge-uninstall-confirm-${id}`} onClick={() => void remove(bridge, id)}>{online ? 'Uninstall' : 'Revoke'}</Button>
              <Button variant="ghost" size="sm" data-debug-id={`settings-bridge-uninstall-cancel-${id}`} onClick={() => setConfirmRemove(false)}>Cancel</Button>
            </div>
          </Alert>
        ) : (
          <div className="flex flex-wrap gap-2">
            <Button variant="secondary" size="sm" data-debug-id={`settings-bridge-rename-btn-${id}`} onClick={() => { setRenaming(true); setRenameValue(bridge.label || ''); }}>Rename</Button>
            {manager && !local ? <Button variant="danger" size="sm" data-debug-id={`settings-bridge-uninstall-btn-${id}`} onClick={() => setConfirmRemove(true)}>Remove bridge</Button> : null}
          </div>
        )}
      </div>
    );
  };

  const content = (
    <div data-debug-id="settings-bridges-panel" className="min-w-0">
      {selectedId ? <Button variant="ghost" size="sm" data-debug-id="settings-bridges-back" onClick={() => open('')}><Icon name="chevron-left" size="sm" /> Bridges</Button> : null}
      {bridgesQuery.isError ? <div data-debug-id="settings-bridges-load-error" className="mt-3"><Alert tone="danger">Unable to load bridges. Check that you are signed in and the Hub is reachable.</Alert></div> : null}
      {actionError ? <div data-debug-id="settings-bridges-error" className="mt-3"><Alert tone="danger">{actionError}</Alert></div> : null}
      {thisMachine}
      {selectedId ? <div className="mt-4">
        {selected ? detail(selected) : bridgesQuery.isFetching ? <Text role="body-sm" tone="muted">Loading bridge…</Text>
          : <Text role="body" tone="muted">This bridge is no longer available. Choose another bridge.</Text>}
      </div> : list}
    </div>
  );
  return onHeadingChange ? content : <PageShell title={title} description={description}>{content}</PageShell>;
}
