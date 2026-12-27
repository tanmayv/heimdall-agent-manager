import { isBridgeConnected } from '../../utils/bridgeConnected.ts';
import { useEntitlements } from '../../hooks/useEntitlements';
import { useCallback, useEffect, useLayoutEffect, useMemo, useState } from 'react';
import {
  type Bridge,
  useBridgeProviderStatus,
  useListBridgesQuery,
  useRenameBridgeMutation,
  useRevokeBridgeMutation,
  useUninstallBridgeMutation,
} from '../../api/endpoints/bridgeSupport';
import { desktopCapabilities } from '../../bridge/desktopBridge';
import { buildRouteHash, getRoutePathname, getRouteSearch } from '../../utils/appLocation';
import { Accordion, Alert, Button, Icon, Input, Link, PageShell, Panel, Spinner, StatusPill, Text } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import type { Tone } from '@ui';
import ProviderIcon from '../providers/ProviderIcon';
import ProviderProfilesSurface from '../providers/ProviderProfilesSurface';
import ThisMachineCard from './ThisMachineCard';
import AddBridgeCard from './AddBridgeCard';
import BridgeAutoUpdateToggle from './BridgeAutoUpdateToggle';
import BridgeSemanticSearch from './BridgeSemanticSearch';
import BridgeBrowserSettings from './BridgeBrowserSettings';
import BridgeRecentErrorsCard from './BridgeRecentErrorsCard';
import PendingEnrollmentsCard from './PendingEnrollmentsCard';
import BridgeUpdateSection from './BridgeUpdateSection';
import BridgeVaultKeyButton from './BridgeVaultKeyButton';
import { bridgeReady } from './bridgeEnrollment';
import { formatLatestVersion, getActiveTaskCount, isBridgeUpdating } from './bridgeUpdate';
import BridgeRestartSection from './BridgeRestartSection';
import { BRIDGE_RESTART_FAILED, BRIDGE_RESTARTING } from './bridgeRestart';

const idOf = (bridge: Bridge) => String(bridge?.bridge_id || bridge?.bridgeId || bridge?.id || '');
const nameOf = (bridge: Bridge) => bridge.label || bridge.machine_hostname || bridge.hostname || idOf(bridge) || 'Bridge';
const hostOf = (bridge: Bridge) => bridge.machine_hostname || bridge.hostname || idOf(bridge);

/** One status word per bridge, used on the list and the bridge page alike. */
function bridgeStatus(bridge: Bridge): { tone: Tone; label: string } {
  if (bridge.plan_disabled_at) return { tone: 'warning', label: 'Over plan limit' };
  if (isBridgeUpdating(bridge)) return { tone: 'info', label: 'Updating' };
  if (bridge.update_status === BRIDGE_RESTARTING) return { tone: 'info', label: 'Restarting' };
  if (bridge.update_status === 'failed') return { tone: 'danger', label: 'Update failed' };
  if (bridge.update_status === BRIDGE_RESTART_FAILED && isBridgeConnected(bridge)) return { tone: 'danger', label: 'Restart failed' };
  if (!isBridgeConnected(bridge)) return { tone: 'neutral', label: 'Offline' };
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
export interface BridgeSettingsHeading { title: string; description: string; focusKey: string }
/** "1 of 3 bridges on your plan" (FTF W03: "0 of 1 enabled" did not say what the 1 was). */
export function bridgePlanUsageLabel(enabled: number, maxBridges: number): string {
  if (maxBridges < 0) return `${enabled} ${enabled === 1 ? 'bridge' : 'bridges'} · unlimited on your plan`;
  return `${enabled} of ${maxBridges} ${maxBridges === 1 ? 'bridge' : 'bridges'} on your plan`;
}

export function bridgePlanUsageHint(maxBridges: number): string {
  if (maxBridges < 0) return 'Your plan has no limit on bridges.';
  return `Your plan includes up to ${maxBridges} ${maxBridges === 1 ? 'bridge' : 'bridges'}. Bridges over the limit are turned off until you upgrade in Account.`;
}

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
  const [renaming, setRenaming] = useState(false);
  const [renameValue, setRenameValue] = useState('');
  const [confirmRemove, setConfirmRemove] = useState(false);
  const [actionError, setActionError] = useState('');
  const [addOpen, setAddOpen] = useState(false);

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
    } catch (err) {
      setActionError(apiErrorText(err, 'Could not rename the bridge. Try again.'));
    }
  }

  async function remove(bridge: Bridge, id: string) {
    setActionError('');
    try {
      // An offline bridge cannot run its own uninstall: revoke it instead.
      if (isBridgeConnected(bridge)) await uninstallBridge({ bridgeId: id, purge: true }).unwrap();
      else await revokeBridge({ bridgeId: id }).unwrap();
      open('');
    } catch (err) {
      setActionError(apiErrorText(err, 'Could not remove the bridge. Try again.'));
    }
  }

  const title = selected ? nameOf(selected) : selectedId || 'Bridges';
  // The page header names the bridge once; the line under it is its status (and its
  // hostname when that differs from the name).
  const description = selected ? [bridgeStatus(selected).label, hostOf(selected) !== nameOf(selected) ? hostOf(selected) : ''].filter(Boolean).join(' · ')
    : selectedId ? 'This bridge is no longer available.'
    : 'The machines that run your agents.';
  // No breadcrumb: the page's own "Bridges" back button already leads up one level.
  useLayoutEffect(() => { onHeadingChange?.({ title, description, focusKey: selectedId || 'overview' }); },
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
          <span className="flex items-center gap-3">
            <Text as="span" role="caption" tone="muted" data-debug-id="settings-bridges-usage" title={bridgePlanUsageHint(entitlements.max_bridges)}>
              {bridgePlanUsageLabel(bridges.filter((b) => !b.plan_disabled_at).length, entitlements.max_bridges)}
            </Text>
            {bridges.length > 0 ? <Button size="sm" variant="secondary" data-debug-id="settings-bridges-add-btn" aria-expanded={addOpen} onClick={() => setAddOpen((v) => !v)}>{addOpen ? 'Hide' : 'Add a bridge'}</Button> : null}
          </span>
        </div>
        {bridgesQuery.isFetching && bridges.length === 0 ? <div role="status" className="flex items-center gap-2"><Spinner size="sm" /><Text as="span" role="body-sm" tone="muted">Loading bridges…</Text></div>
          : bridges.length === 0 ? <div data-debug-id="settings-bridges-empty"><AddBridgeCard /></div>
          : <div className="grid grid-cols-1 gap-2">
            {bridges.map((bridge) => {
              const id = idOf(bridge);
              const status = bridgeStatus(bridge);
              // The hostname line is dropped when it repeats the name.
              const host = hostOf(bridge) !== nameOf(bridge) ? hostOf(bridge) : '';
              return <Panel key={id} padding="none" data-debug-id={`settings-bridge-card-${id}`} onClick={() => open(id)}>
                <span className="flex min-w-0 items-center gap-3 px-4 py-3">
                  <span className="min-w-0 flex-1">
                    <Text as="span" role="title" className="block truncate">{nameOf(bridge)}{localBridgeId === id ? <Text as="span" role="caption" tone="muted"> · this machine</Text> : null}</Text>
                    {host ? <Text as="span" role="code-sm" tone="muted" className="block truncate">{host}</Text> : null}
                  </span>
                  <span className="hidden sm:flex"><ProviderLogos bridge={bridge} /></span>
                  <StatusPill tone={status.tone}>{status.label}</StatusPill>
                  <Icon name="chevron-right" size="sm" className="shrink-0 text-muted" />
                </span>
              </Panel>;
            })}
          </div>}
        {bridges.length > 0 && addOpen ? <div className="mt-3"><AddBridgeCard /></div> : null}
      </div>
    </>
  );

  const detail = (bridge: Bridge) => {
    const id = idOf(bridge);
    const online = isBridgeConnected(bridge);
    const local = id === localBridgeId;
    const agents = getActiveTaskCount(bridge);
    const facts = [
      [bridge.machine_os || bridge.os, bridge.machine_arch || bridge.arch].filter(Boolean).join(' · '),
      bridge.target ? `target ${bridge.target}` : '',
      `${agents} active ${agents === 1 ? 'agent' : 'agents'}`,
      bridge.last_seen_at ? `last seen ${new Date(bridge.last_seen_at).toLocaleString()}` : '',
    ].filter(Boolean);
    // Settings first (updates, providers, search, browser, access), then the
    // machine-level actions, then read-only diagnostics. The version is shown once,
    // in the update panel; the header already carries the status.
    return (
      <div key={id} data-debug-id={`settings-bridge-row-${id}`} className="min-w-0 space-y-8">
        {bridge.plan_disabled_at ? <Alert tone="warning">This bridge is over your plan's limit. <Link href="#/settings/account" data-debug-id={`settings-bridge-plan-upgrade-${id}`}>Upgrade your plan to enable it</Link></Alert> : null}

        <section className="space-y-3" aria-labelledby={`bridge-updates-${id}`} data-debug-id={`settings-bridge-updates-${id}`}>
          <Text as="h2" role="heading" id={`bridge-updates-${id}`}>Updates</Text>
          <BridgeUpdateSection bridge={bridge} id={id} ready={bridgeReady(bridge)} />
          {bridge.update_warning ? <Text role="caption" tone="warning" data-debug-id={`settings-bridge-update-warning-${id}`}>{bridge.update_warning}</Text> : null}
          <BridgeAutoUpdateToggle bridgeId={id} online={online} />
        </section>

        <ProviderProfilesSurface bridge={bridge} />

        <BridgeSemanticSearch bridgeId={id} bridge={bridge} online={online} thisMachine={local} />

        <BridgeBrowserSettings bridgeId={id} bridge={bridge} online={online} />

        <section className="space-y-3" aria-labelledby={`bridge-access-${id}`}>
          <Text as="h2" role="heading" id={`bridge-access-${id}`}>Access</Text>
          <BridgeVaultKeyButton bridgeId={id} />
        </section>

        <BridgeRestartSection bridge={bridge} id={id} name={nameOf(bridge)} online={online} />

        <Panel padding="sm" data-debug-id={`settings-bridge-diagnostics-${id}`} className="min-w-0">
          <Accordion>
            <Accordion.Item value="diagnostics" debugId={`settings-bridge-diagnostics-toggle-${id}`} title={<Text as="span" role="title">Diagnostics</Text>}>
              <div className="space-y-3">
                <Text role="body-sm" tone="muted">{facts.join(' · ')}</Text>
                {bridge.latest_version && bridge.latest_source ? <Text role="caption" tone="muted">Latest release: {formatLatestVersion(bridge)} ({bridge.latest_source})</Text> : null}
                {bridge.update_fallback_reason ? <Text role="caption" tone="muted" title={bridge.update_fallback_reason}>The release list could not be checked, so updates use the version the Hub knows about.</Text> : null}
                <BridgeRecentErrorsCard bridgeId={id} />
                <Text role="caption" tone="muted" data-debug-id={`settings-bridge-id-${id}`}>Bridge ID <Text as="span" role="code-sm">{id}</Text></Text>
              </div>
            </Accordion.Item>
          </Accordion>
        </Panel>

        {confirmRemove ? (
          <Alert tone="danger" title={online ? `Uninstall ${nameOf(bridge)}?` : `Revoke ${nameOf(bridge)}?`}>
            {online ? 'The bridge uninstalls itself and wipes its secrets on that machine.' : 'The bridge is offline, so it is revoked on the Hub instead.'}
            <div className="mt-3 flex flex-wrap gap-2">
              <Button variant="danger" size="sm" data-debug-id={`settings-bridge-uninstall-confirm-${id}`} onClick={() => void remove(bridge, id)}>{online ? 'Uninstall' : 'Revoke'}</Button>
              <Button variant="ghost" size="sm" data-debug-id={`settings-bridge-uninstall-cancel-${id}`} onClick={() => setConfirmRemove(false)}>Cancel</Button>
            </div>
          </Alert>
        ) : renaming ? (
          <form className="flex flex-wrap items-center gap-2" onSubmit={(event) => { event.preventDefault(); void saveRename(id); }}>
            <Input data-debug-id={`settings-bridge-rename-input-${id}`} value={renameValue} onChange={setRenameValue} size="sm" className="min-w-0 max-w-xs flex-1" autoFocus aria-label="Bridge name" />
            <Button type="submit" variant="primary" size="sm" data-debug-id={`settings-bridge-rename-save-${id}`} disabled={!renameValue.trim()}>Save</Button>
            <Button variant="ghost" size="sm" data-debug-id={`settings-bridge-rename-cancel-${id}`} onClick={() => setRenaming(false)}>Cancel</Button>
          </form>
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
        {selected ? detail(selected) : bridgesQuery.isFetching ? <div role="status" className="flex items-center gap-2"><Spinner size="sm" /><Text as="span" role="body-sm" tone="muted">Loading bridge…</Text></div>
          : <Text role="body" tone="muted">This bridge is no longer available. Choose another bridge.</Text>}
      </div> : list}
    </div>
  );
  return onHeadingChange ? content : <PageShell title={title} description={description}>{content}</PageShell>;
}
