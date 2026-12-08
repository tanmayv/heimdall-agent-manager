/**
 * The Agent settings panel's content for one instance, from useAgentRuntimeConfig:
 * the Runtime card, sections 2-5 (bridge, model, connection, permissions) and the
 * staged-changes footer. The conversation's AgentSettingsPanel and the Home Agents
 * widget both lay these out.
 */
import { useEffect, useState } from 'react';
import type React from 'react';
import { runtimeTransportOr } from '../../api/runtimeTransport';
import { projectEditHref } from '../projects/projectModel';
import { ApplyFooter } from './ApplyFooter';
import { BridgeSection } from './BridgeSection';
import { ConnectionSection } from './ConnectionSection';
import { ModelSection } from './ModelSection';
import { ProviderGroupRunNotice, ProviderGroupStatus } from '../providers/ProviderGroupStatus';
import { PermissionsSection } from './PermissionsSection';
import { RuntimeSection, forceStopVisible, providerDisplayName, runtimeSectionView } from './RuntimeSection';
import { acpAvailabilityCopy } from './acpAvailabilityCopy';
import { bridgeRowsView, lastCheckedAt } from './agentSettingsDraft';
import { applyFooterView } from './useApplyAgentSettings';
import type { AgentRuntimeConfig } from './useAgentRuntimeConfig';

/** Now, ticking every 30s while shown: the Runtime card's uptime and the footer's waits. */
export function usePanelNow(shown: boolean): number {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (!shown) return;
    setNow(Date.now());
    const timer = setInterval(() => setNow(Date.now()), 30_000);
    return () => clearInterval(timer);
  }, [shown]);
  return now;
}

export interface AgentRuntimeSectionsOptions {
  agentLabel: string;
  now: number;
  /** Touch layout: every control at least 44px. */
  touch: boolean;
  /** Bridges the instance may move to (a bot's placement rules); default all. */
  allowsBridge?: (bridgeId: string) => boolean;
  /** Extra reasons Start is unavailable (the conversation cannot be written). */
  startBlocked?: boolean;
}

export function agentRuntimeSections(config: AgentRuntimeConfig, options: AgentRuntimeSectionsOptions): {
  runtime: React.ReactNode;
  sections: React.ReactNode;
  footer: React.ReactNode;
} {
  const c = config;
  const { lifecycle, instance, operation, applyFlow, draftConfig } = c;
  const pendingAction =
    lifecycle.isPending('force_restart') ? 'force_restart'
      : lifecycle.isPending('force_stop') ? 'force_stop'
        : lifecycle.isPending('restart') ? 'restart'
          : lifecycle.isPending('start') ? 'start'
            : lifecycle.isPending('stop') ? 'stop'
              : null;
  const runtime = (
    <RuntimeSection
      view={runtimeSectionView({
        runtimeStatus: c.runtimeStatus,
        startupStatus: c.startupStatus,
        activityStatus: c.activityStatus,
        startedAt: String(instance?.started_at || instance?.startedAt || ''),
        stopReason: String(instance?.stop_reason || ''),
        operations: c.operationQuery.data?.operations,
        operationInFlight: c.operationInFlight,
        restartPending: lifecycle.isPending('restart') || applyFlow.state.phase === 'restarting',
        now: options.now,
      })}
      bridgeLabel={c.bridgeLabel}
      provider={c.instanceProvider}
      model={c.instanceModel}
      transport={runtimeTransportOr(instance?.runtime_transport)}
      folder={String(instance?.project_path || '')}
      agentLabel={options.agentLabel}
      touch={options.touch}
      actionsDisabled={
        !c.agentInstanceId || c.runtimeActionBusy || c.runtimeStopping || c.operationBlocksInput ||
        (c.needsStart && Boolean(options.startBlocked))
      }
      showForceStop={forceStopVisible(c.runtimeStatus, c.operationBlocksInput)}
      forceDisabled={c.forceActionBusy}
      bridgeOffline={c.forceBridgeOffline}
      pendingAction={pendingAction}
      statusMessage={c.reconfigStatus}
      onStart={() => void c.toggleRuntime()}
      onStop={() => void c.stopRuntime()}
      onRestart={() => void c.restartRuntime()}
      onForceStop={() => void c.forceRuntime('stop')}
      onForceRestart={() => void c.forceRuntime('restart')}
    />
  );

  // Every control edits the draft; nothing applies on click. The pickers are never
  // locked by the agent's state: a broken runtime is when switching matters most.
  const disabled = !c.agentInstanceId;
  const draftBridgeLabel = c.bridgeLabelOf(c.destinationBridgeId);
  const draftProviderOption = c.draftProviderOptions.find((p) => p.id === (draftConfig.providerProfile || draftConfig.provider));
  const draftGroup = draftConfig.providerGroupId ? c.providerGroups.find((g) => g.provider_group_id === draftConfig.providerGroupId) : undefined;
  // The instance runs on the draft's group, on the draft's bridge: show where it runs now.
  const draftGroupRunning = Boolean(draftConfig.providerGroupId) && draftConfig.providerGroupId === c.instanceGroupId
    && draftConfig.bridgeId === c.instanceBridgeId && Boolean(c.instanceProvider);
  const groupPickAllowed = draftGroupRunning && Boolean(c.agentInstanceId);
  const rowsInput = {
    currentBridgeId: c.instanceBridgeId,
    projectId: c.projectId,
    bridgePaths: c.projectQuery.data?.bridge_paths || [],
    defaultPath: String(c.projectQuery.data?.project?.default_path || ''),
    currentFolder: String(instance?.project_path || ''),
  };
  const allowed = options.allowsBridge;
  const sections = (
    <>
      <BridgeSection
        view={bridgeRowsView({ ...rowsInput, bridges: allowed ? c.bridges.filter((b: any) => allowed(String(b?.bridge_id || b?.id || ''))) : c.bridges })}
        selected={c.destinationBridgeId}
        onSelect={(id) => c.dispatchDraft({ type: 'bridge', bridgeId: id, providers: null })}
        manageFoldersHref={c.projectId ? projectEditHref(c.projectId) : undefined}
        disabled={disabled}
        loading={!c.bridgesQuery.data}
        touch={options.touch}
      />
      <ModelSection
        providers={c.draftProviderOptions}
        loaded={c.draftProvidersLoaded}
        selectedProvider={draftConfig.providerProfile || draftConfig.provider}
        selectedModel={draftConfig.model}
        bridgeLabel={draftBridgeLabel}
        onSelectProvider={(id) => c.dispatchDraft({ type: 'provider', id, providers: c.draftProviderOptions })}
        onSelectModel={(next) => c.dispatchDraft({ type: 'model', model: next })}
        onRefresh={() => void c.refreshDraftModels()}
        refreshing={c.refreshingModels}
        checkedAt={lastCheckedAt(c.draftProviderOptions)}
        refreshError={c.draftRefreshError}
        disabled={disabled}
        touch={options.touch}
        groups={c.providerGroups}
        selectedGroupId={draftConfig.providerGroupId || ''}
        selectedGroupStrategy={draftConfig.providerGroupStrategy || ''}
        onSelectGroup={(groupId) => c.dispatchDraft({ type: 'group', groupId })}
        onSelectGroupStrategy={(strategy) => c.dispatchDraft({ type: 'groupStrategy', strategy })}
        groupNowOn={draftGroupRunning ? { provider: c.instanceProvider, model: c.instanceModel } : null}
        groupNotice={draftGroup && draftGroupRunning ? (
          <ProviderGroupRunNotice
            group={draftGroup}
            bridgeId={c.instanceBridgeId}
            agentId={c.agentId}
            strategy={draftConfig.providerGroupStrategy || ''}
            active={{ provider: c.instanceProvider, provider_profile: c.instanceProfile, model: c.instanceModel, runtime_transport: c.instanceTransport }}
            data-debug-id="agent-panel-model-group-notice"
          />
        ) : null}
        groupStatus={draftGroup ? (
          <ProviderGroupStatus
            group={draftGroup}
            bridgeId={draftConfig.bridgeId}
            bridgeLabel={draftBridgeLabel}
            agentId={c.agentId}
            strategy={draftConfig.providerGroupStrategy || ''}
            // The active entry only while the instance runs on this group, on this bridge.
            active={draftGroup.provider_group_id === c.instanceGroupId && draftConfig.bridgeId === c.instanceBridgeId
              ? { provider: c.instanceProvider, provider_profile: c.instanceProfile, model: c.instanceModel, runtime_transport: c.instanceTransport }
              : null}
            providerLabel={providerDisplayName}
            touch={options.touch}
            // "Use this" restarts the instance on an entry once, only where it runs:
            // this group on its own bridge, with no unapplied group/bridge change.
            onUseEntry={groupPickAllowed ? (entry) => void c.restartOnEntry(entry) : undefined}
            useEntryDisabled={c.runtimeActionBusy || c.runtimeStopping}
            useEntryPending={c.pickingEntryPosition}
            confirmUseEntry={c.isWorking}
            data-debug-id="agent-panel-model-group-status"
          />
        ) : null}
      />
      <ConnectionSection
        selected={draftConfig.transport}
        onSelect={(transport) => c.dispatchDraft({ type: 'transport', transport })}
        acp={acpAvailabilityCopy(draftProviderOption?.acp, { provider: c.providerLabelOf(draftConfig), bridge: draftBridgeLabel })}
        onFix={(fix) => void c.fixDraftConnection(fix)}
        fixPending={c.fixPending}
        fixError={c.draftFixError}
        disabled={disabled}
        touch={options.touch}
      />
      <PermissionsSection
        bypass={draftConfig.bypass}
        transport={draftConfig.transport}
        providerLabel={c.providerLabelOf(draftConfig)}
        onChange={(bypass) => c.dispatchDraft({ type: 'bypass', bypass })}
        disabled={disabled}
        touch={options.touch}
      />
    </>
  );

  const destinationFolder = bridgeRowsView({ ...rowsInput, bridges: c.bridges })
    .rows.find((row) => row.bridgeId === c.destinationBridgeId)?.folder || '';
  const footer = (
    <ApplyFooter
      view={applyFooterView({
        changes: applyFlow.changes,
        flow: applyFlow.state,
        midTurn: c.isWorking,
        stopped: c.needsStart,
        destinationBridge: draftBridgeLabel,
        destinationFolder,
        blockedMessage: c.draftApplyBlocked?.message || '',
        issues: applyFlow.changes.length ? c.stagedConfigurationIssues : [],
        // A starting or stopping runtime does not hold Apply (the Hub stops the old
        // run first); only a switch already in flight does, and Stop ends that.
        busy: !c.agentInstanceId || (operation?.phase !== 'recovery_required' && c.operationBlocksInput),
        now: options.now,
      })}
      touch={options.touch}
      onApply={() => void (operation?.phase === 'recovery_required' ? applyFlow.retry() : applyFlow.apply())}
      onRestartNow={() => void applyFlow.restartNow()}
      onCancel={() => void applyFlow.cancelWaiting()}
      onDiscard={() => { applyFlow.clear(); c.resetRuntimeConfiguration(); }}
    />
  );
  return { runtime, sections, footer };
}
