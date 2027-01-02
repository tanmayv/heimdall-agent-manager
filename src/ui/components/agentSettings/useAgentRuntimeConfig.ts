/**
 * useAgentRuntimeConfig — everything behind an agent instance's runtime settings,
 * for any surface that shows them: the conversation (its Agent settings panel and
 * the older modal) and the Home Agents widget.
 *
 * It owns the instance and its bridges, the reconfiguration operation, the staged
 * draft (bridge, provider, model, connection, permissions), what blocks Apply, the
 * Apply flow and the runtime actions (start, stop, restart, force). The surface owns
 * only how they are laid out (AgentRuntimeSections.tsx renders the panel's sections).
 */
import { isBridgeConnected } from '../../utils/bridgeConnected.ts';
import { useEffect, useMemo, useRef, useState } from 'react';
import {
  agentErrorText,
  reconfigurationBlocksInput,
  reconfigurationSettled,
  useCancelInstanceConfigurationMutation,
  useFetchAgentInstanceQuery,
  useListInstanceReconfigurationsQuery,
  type InstanceReconfiguration,
} from '../../api/endpoints/agents';
import {
  normalizeBridgeCapabilities,
  useBridgeProviderStatus,
  useDiscoverBridgeProvidersMutation,
  useInstallAcpAdapterMutation,
  useListBridgeProvidersQuery,
  useListBridgesQuery,
  useRefreshBridgeModelsMutation,
  useUpdateBridgeMutation,
  type AcpAvailabilityFix,
} from '../../api/endpoints/bridgeSupport';
import { useSaveLaunchRuntimeMutation } from '../../api/endpoints/conversationLaunch';
import { useFetchProjectQuery } from '../../api/endpoints/projects';
import { useListProviderGroupsQuery, type ProviderGroupEntry } from '../../api/endpoints/providerGroups';
import { runtimeTransportOr } from '../../api/runtimeTransport';
import { lifecycleResult, useAgentLifecycle, type LifecycleAction, type LifecycleResult } from '../../hooks/useAgentLifecycle';
import { conversationConfigurationIssues } from '../../utils/conversationConfigurationValidity';
import { runtimeStateFromStatus } from '../ui/patterns/RuntimeChip';
import { effectivePermissionMode, permissionToggleRequest } from '../workbench/permissionToggleModel';
import { launchRuntimeOf, sameLaunchRuntime } from '../chat/launcher/launchRuntime';
import type { ForceAction } from './ForceStopDialog';
import { providerDisplayName } from './RuntimeSection';
import {
  applyBlockedReason,
  draftDiff,
  providerOptionsFromStatus,
  reconcileDraftProviders,
  reduceAgentDraft,
  type AgentConfig,
  type AgentDraftAction,
  type RuntimeTransport,
} from './agentSettingsDraft';
import { useApplyAgentSettings } from './useApplyAgentSettings';

export function runtimeNeedsStart(status: string): boolean {
  const normalized = String(status || '').toLowerCase();
  return !normalized || normalized === 'stopped' || normalized === 'failed' || normalized === 'unreachable';
}

export function runtimeIsStopping(status: string): boolean {
  return String(status || '').toLowerCase() === 'stopping';
}

export function bridgeIdOf(bridge: any): string {
  return String(bridge?.bridge_id || bridge?.id || '');
}

export interface AgentRuntimeConfigInput {
  instanceId: string;
  /** The agent the instance belongs to, when the surface knows it before the instance loads. */
  agentId?: string;
  /** Fallbacks while the instance loads (the conversation carries them). */
  fallbackProjectId?: string;
  fallbackRuntimeStatus?: string;
  fallbackStartupStatus?: string;
  /** A settings surface is open: provider status is fetched (and polled) only then. */
  settingsOpen: boolean;
  /** The panel is open: the draft bridge's provider rows are fetched only then. */
  panelOpen: boolean;
  /** Where the instance may run (a shared bot conversation's placement rules); absent = anywhere. */
  placement?: {
    allows: (bridge: string, provider?: string, model?: string) => boolean;
    rulesLoaded: boolean;
  };
  /** Polling for an operation this surface accepted (ms, 0 = none). */
  operationPollMs?: (accepted: InstanceReconfiguration | null) => number;
}

export function useAgentRuntimeConfig(input: AgentRuntimeConfigInput) {
  const { instanceId: agentInstanceId, settingsOpen, panelOpen, placement } = input;
  const [reconfigStatus, setReconfigStatus] = useState('');
  // The last start/stop/restart/force asked from this surface and how it answered (the
  // conversation's runtime line shows a failure until the next request).
  const lastAction = useRef<LifecycleAction | null>(null);
  const [lastResult, setLastResult] = useState<{ action: LifecycleAction; result: LifecycleResult } | null>(null);
  const lifecycle = useAgentLifecycle({ inline: result => {
    if (result) setReconfigStatus(result.message);
    setLastResult(result && lastAction.current ? { action: lastAction.current, result } : null);
  } });

  // agent_instance/* events carry the complete instance summary and are patched into this entry.
  const instanceQuery = useFetchAgentInstanceQuery({ instanceId: agentInstanceId }, { skip: !agentInstanceId });
  const instance = instanceQuery.data?.instance || null;
  const agentId = String(input.agentId || instance?.agent_id || '');
  const instanceProvider = String(instance?.provider || '');
  const instanceModel = String(instance?.model || '');
  const instanceBridgeId = String(instance?.bridge_id || instance?.bridgeId || '');
  const instanceProfile = String(instance?.provider_profile || instanceProvider);
  // Provider Groups (REQ-PG-6): provider/model above are then the active entry.
  const instanceGroupId = String(instance?.provider_group_id || '');
  const instanceGroupStrategy = String(instance?.provider_group_strategy || '');
  const projectId = String(instance ? instance.project_id ?? instance.projectId ?? '' : input.fallbackProjectId || '');
  const projectQuery = useFetchProjectQuery({ projectId }, { skip: !projectId });
  const runtimeStatus = String(instance?.runtime_status || instance?.runtimeStatus || input.fallbackRuntimeStatus || '');
  const startupStatus = String(instance?.startup_status || instance?.startupStatus || input.fallbackStartupStatus || '').toLowerCase();
  const isStarting = startupStatus === 'starting' || runtimeStateFromStatus(runtimeStatus) === 'starting';
  const activityStatus = String(instance?.activity_status || instance?.activityStatus || '').toLowerCase();
  const isWorking = runtimeStateFromStatus(runtimeStatus) === 'live' &&
    (activityStatus === 'active' || activityStatus === 'busy' || activityStatus === 'working');

  // ---- The staged draft. null / '' follows the running instance.
  const settingsEditedRef = useRef(false);
  const [stagedBridgeId, setStagedBridgeId] = useState<string | null>(null);
  const [provider, setProvider] = useState('');
  const [providerProfile, setProviderProfile] = useState('');
  const [model, setModel] = useState('');
  const [stagedTransport, setStagedTransport] = useState<RuntimeTransport | null>(null);
  const [stagedBypass, setStagedBypass] = useState<boolean | null>(null);
  // null follows the instance's group; '' leaves the group for the provider above.
  const [stagedGroupId, setStagedGroupId] = useState<string | null>(null);
  const [stagedGroupStrategy, setStagedGroupStrategy] = useState<string | null>(null);
  // A bridge picked in the panel whose provider status has not answered yet: once it
  // does, the draft falls back to an installed provider (reconcileDraftProviders).
  const [draftBridgeCheck, setDraftBridgeCheck] = useState<string | null>(null);
  const [acceptedOperation, setAcceptedOperation] = useState<InstanceReconfiguration | null>(null);

  const editingRuntime =
    settingsOpen ||
    stagedBridgeId !== null ||
    stagedGroupId !== null ||
    Boolean(provider && provider !== instanceProvider) ||
    Boolean(providerProfile && providerProfile !== instanceProfile) ||
    Boolean(model && model !== instanceModel);

  // Bridge status/update/revoke events patch or invalidate this list.
  const bridgesQuery = useListBridgesQuery(undefined);
  const bridges: any[] = bridgesQuery.data?.bridges || [];
  const instanceBridgeRow = useMemo(() => bridges.find((b: any) => bridgeIdOf(b) === instanceBridgeId), [bridges, instanceBridgeId]);
  // Provider status for the instance's bridge only (it gates sending); polled only while editing.
  const instanceProviders = useBridgeProviderStatus(instanceBridgeRow, { live: editingRuntime });
  const instanceBridge = instanceProviders.bridge;
  const destinationBridgeId = stagedBridgeId ?? instanceBridgeId;
  const destinationProjectId = projectId;
  const destinationBridgeRow = useMemo(() => bridges.find((b: any) => bridgeIdOf(b) === destinationBridgeId), [bridges, destinationBridgeId]);
  const stagingOtherBridge = destinationBridgeId !== instanceBridgeId;
  const destinationProviders = useBridgeProviderStatus(destinationBridgeRow, { skip: !stagingOtherBridge, live: editingRuntime });
  const destination = stagingOtherBridge ? destinationProviders : instanceProviders;
  const destinationBridge = destination.bridge;

  const operationQuery = useListInstanceReconfigurationsQuery(
    { instanceId: agentInstanceId },
    {
      // A deleted instance (404) has no reconfigurations to poll either.
      skip: !agentInstanceId,
      // Event-driven: every phase advance publishes agent_instance_reconfiguration; the
      // surface may add a slow fallback while an operation it accepted is unsettled.
      pollingInterval: input.operationPollMs?.(acceptedOperation) ?? 0,
      skipPollingIfUnfocused: true,
    },
  );
  const serverOperation = operationQuery.data?.operations?.[0];
  const operation =
    acceptedOperation &&
    (!serverOperation ||
      (serverOperation.operation_id === acceptedOperation.operation_id &&
        serverOperation.revision < acceptedOperation.revision))
      ? acceptedOperation
      : serverOperation;
  const operationInFlight = Boolean(operation && ['prepared', 'stopping', 'source_stopped', 'launching'].includes(operation.phase));
  // A change queued after the current turn (waiting_for_idle) keeps the runtime actions usable.
  const operationBlocksInput = reconfigurationBlocksInput(operation);
  const bridgeLabel = String(instanceBridge?.label || instanceBridge?.machine_hostname || instanceBridgeId || '');
  const currentCaps = useMemo(() => normalizeBridgeCapabilities(instanceBridge), [instanceBridge]);
  const caps = useMemo(() => normalizeBridgeCapabilities(destinationBridge), [destinationBridge]);

  const needsStart = runtimeNeedsStart(runtimeStatus);
  const runtimeStopping = runtimeIsStopping(runtimeStatus);
  const runtimeActionBusy = operationInFlight || lifecycle.isPending('retry') || lifecycle.isPending('reconfigure') || lifecycle.isPending();

  // ---- Keep the draft in step with the instance and its operation.
  useEffect(() => {
    if (settingsEditedRef.current) return;
    setProvider(instanceProvider);
    setProviderProfile(instanceProfile);
    setModel(instanceModel);
  }, [instanceProvider, instanceModel, instance?.provider_profile]); // eslint-disable-line react-hooks/exhaustive-deps
  const observedOperationRef = useRef<InstanceReconfiguration | undefined>(undefined);
  const clearDraft = () => {
    settingsEditedRef.current = false;
    setStagedBridgeId(null);
    setStagedTransport(null);
    setStagedBypass(null);
    setStagedGroupId(null);
    setStagedGroupStrategy(null);
    setDraftBridgeCheck(null);
  };
  useEffect(() => {
    observedOperationRef.current = undefined;
    clearDraft();
    setAcceptedOperation(null);
    setProvider(instanceProvider);
    setProviderProfile(instanceProfile);
    setModel(instanceModel);
    setReconfigStatus('');
  }, [agentInstanceId]); // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => {
    if (!operation || !operationBlocksInput || operation.failure_code === 'force_stopping') return;
    settingsEditedRef.current = true;
    setStagedBridgeId(operation.destination.bridge_id);
    setProvider(operation.destination.provider);
    setProviderProfile(operation.destination.provider_profile || operation.destination.provider);
    setModel(operation.destination.model);
  }, [operation?.operation_id, operation?.phase]); // eslint-disable-line react-hooks/exhaustive-deps
  // React to an operation settling WHILE this surface watches it, never to a settled
  // operation it merely loads (an instance reconfigured long ago reports `ready`).
  useEffect(() => {
    const previous = observedOperationRef.current;
    observedOperationRef.current = operation;
    if (!operation || !reconfigurationSettled(previous, operation)) return;
    setAcceptedOperation(null);
    setReconfigStatus('');
    if (operation.phase !== 'ready') return;
    clearDraft();
    setProvider(operation.destination.provider);
    setProviderProfile(operation.destination.provider_profile || operation.destination.provider);
    setModel(operation.destination.model);
  }, [operation?.operation_id, operation?.phase, operation?.failure_code]); // eslint-disable-line react-hooks/exhaustive-deps

  // ---- Draft (rules in agentSettingsDraft.ts).
  const effectiveProfile = providerProfile || instanceProfile;
  const effectiveProvider = provider || instanceProvider;
  const effectiveModel = model || instanceModel;
  const draftGroupId = stagedGroupId ?? instanceGroupId;
  const draftGroupStrategy = draftGroupId ? (stagedGroupStrategy ?? (draftGroupId === instanceGroupId ? instanceGroupStrategy : '')) : '';
  const selectionChangesConfig =
    Boolean(agentInstanceId) &&
    (destinationBridgeId !== instanceBridgeId ||
      draftGroupId !== instanceGroupId ||
      (draftGroupId && draftGroupStrategy !== instanceGroupStrategy) ||
      (effectiveProvider && effectiveProvider !== instanceProvider) ||
      effectiveProfile !== instanceProfile ||
      (effectiveModel && effectiveModel !== instanceModel));
  const instanceTransport: RuntimeTransport = runtimeTransportOr(instance?.runtime_transport);
  const instanceBypass = effectivePermissionMode(instance) === 'yolo';
  const currentConfig: AgentConfig = {
    bridgeId: instanceBridgeId, provider: instanceProvider, providerProfile: instanceProfile,
    model: instanceModel, transport: instanceTransport, bypass: instanceBypass,
    providerGroupId: instanceGroupId, providerGroupStrategy: instanceGroupStrategy,
  };
  const draftConfig: AgentConfig = {
    bridgeId: destinationBridgeId, provider: effectiveProvider, providerProfile: effectiveProfile,
    model: effectiveModel, transport: stagedTransport ?? instanceTransport, bypass: stagedBypass ?? instanceBypass,
    providerGroupId: draftGroupId, providerGroupStrategy: draftGroupStrategy,
  };
  // The user's Provider Groups, listed inside the Provider selector (only while editing).
  const providerGroupsQuery = useListProviderGroupsQuery(undefined, { skip: !panelOpen && !instanceGroupId });
  const providerGroups = providerGroupsQuery.data || [];
  const groupLabelOf = (id: string) => providerGroups.find((g) => g.provider_group_id === id)?.name || id;
  // Provider rows for the DRAFT bridge; provider_status_changed refetches it (live installs).
  const draftProvidersQuery = useListBridgeProvidersQuery({ bridgeId: destinationBridgeId }, { skip: !destinationBridgeId || !panelOpen });
  const draftProviderOptions = useMemo(
    () => providerOptionsFromStatus(draftProvidersQuery.currentData).flatMap(option => {
      if (!placement) return [option];
      const models = option.models.filter(m => placement.allows(destinationBridgeId, option.provider, m));
      return models.length ? [{ ...option, models }] : [];
    }),
    [draftProvidersQuery.currentData, placement, destinationBridgeId],
  );
  const draftProvidersLoaded = Boolean(draftProvidersQuery.currentData) || draftProvidersQuery.isError;
  const bridgeLabelOf = (id: string) => {
    const row = bridges.find((b: any) => bridgeIdOf(b) === id);
    return String(row?.label || row?.machine_hostname || id || '');
  };
  const providerLabelOf = (config: AgentConfig) =>
    draftProviderOptions.find((p) => p.id === (config.providerProfile || config.provider))?.label || providerDisplayName(config.provider);
  const draftChanges = agentInstanceId ? draftDiff(currentConfig, draftConfig, { bridgeLabel: bridgeLabelOf, providerLabel: providerLabelOf, groupLabel: groupLabelOf }) : [];

  // Model refresh and the ACP fixes act on the DRAFT bridge.
  const [refreshBridgeModels, refreshModelsState] = useRefreshBridgeModelsMutation();
  const [updateBridgeRequest, updateBridgeState] = useUpdateBridgeMutation();
  const [installAcpAdapter, installAcpState] = useInstallAcpAdapterMutation();
  const [discoverBridgeProviders, discoverProvidersState] = useDiscoverBridgeProvidersMutation();
  const [draftRefreshError, setDraftRefreshError] = useState('');
  const [draftFixError, setDraftFixError] = useState('');
  useEffect(() => { setDraftRefreshError(''); setDraftFixError(''); }, [destinationBridgeId]);
  async function refreshDraftModels() {
    if (!destinationBridgeId) return;
    setDraftRefreshError('');
    try { await refreshBridgeModels({ bridgeId: destinationBridgeId }).unwrap(); }
    catch (err) { setDraftRefreshError(agentErrorText(err, 'Could not check models.')); }
  }
  async function fixDraftConnection(fix: AcpAvailabilityFix) {
    if (!destinationBridgeId) return;
    setDraftFixError('');
    try {
      if (fix === 'update_bridge') await updateBridgeRequest({ bridgeId: destinationBridgeId }).unwrap();
      else if (fix === 'install_adapter') await installAcpAdapter({ bridgeId: destinationBridgeId, provider: draftConfig.provider }).unwrap();
      // check_now: provider discovery is the stage that records the ACP adapter state.
      else await discoverBridgeProviders({ bridgeId: destinationBridgeId }).unwrap();
    } catch (err) {
      setDraftFixError(agentErrorText(err, 'The request failed.'));
    }
  }
  const fixPending = discoverProvidersState.isLoading || updateBridgeState.isLoading || installAcpState.isLoading;
  // The panel's gate. The old modal keeps its own rules: the draft bridge's provider status is not fetched there.
  const draftApplyBlocked = panelOpen ? applyBlockedReason(draftConfig, draftProvidersLoaded ? draftProviderOptions : null) : null;

  // ---- What blocks the current configuration (sending) and the staged one (Apply).
  const validityInput = {
    instanceLoaded: Boolean(instance),
    instanceError: instanceQuery.isError,
    bridgeId: instanceBridgeId,
    bridge: instanceBridge,
    bridgesLoaded: Boolean(bridgesQuery.data),
    bridgesError: bridgesQuery.isError,
    projectId,
    project: projectQuery.data?.project,
    projectLoaded: Boolean(projectQuery.data),
    projectError: projectQuery.isError,
    provider: instanceProvider,
    providerProfile: instanceProfile,
    model: instanceModel,
    capabilities: currentCaps,
    capabilitiesLoaded: !instanceBridge || instanceProviders.loaded,
  };
  const configurationIssues = conversationConfigurationIssues(validityInput);
  const stagedConfigurationIssues = conversationConfigurationIssues({
    ...validityInput,
    bridgeId: destinationBridgeId,
    bridge: destinationBridge,
    projectId: destinationProjectId,
    project: projectQuery.data?.project,
    projectLoaded: Boolean(projectQuery.data),
    projectError: projectQuery.isError,
    provider: effectiveProvider,
    providerProfile: effectiveProfile,
    model: effectiveModel,
    capabilities: caps,
    capabilitiesLoaded: !destinationBridge || destination.loaded,
  });
  if (draftGroupId) {
    // A group picks a launchable entry on the destination bridge itself (the Hub
    // refuses the change when none is valid): the active entry's checks do not apply.
    for (let i = stagedConfigurationIssues.length - 1; i >= 0; i--) {
      if (/^(Provider\b|Model\/tier\b)/.test(stagedConfigurationIssues[i])) stagedConfigurationIssues.splice(i, 1);
    }
  }
  if (placement && selectionChangesConfig && !draftGroupId && !placement.allows(destinationBridgeId, effectiveProvider, effectiveModel)) {
    stagedConfigurationIssues.push(!placement.rulesLoaded
      ? 'Bot placement rules are unavailable. Check placement in Settings before applying.'
      : 'This machine, provider and model are not allowed by the bot placement rules.');
  }
  if (destinationBridge && !isBridgeConnected(destinationBridge) &&
    !stagedConfigurationIssues.some((issue) => issue.includes('connection is disconnected'))) {
    stagedConfigurationIssues.push('Destination bridge is not connected. Reconnect it or choose a connected bridge before Apply.');
  }
  if (destinationBridge && !destinationBridge.reconfiguration_supported) {
    stagedConfigurationIssues.push('Update the destination bridge before applying configuration changes.');
  }
  if (instanceBridge && !instanceBridge.reconfiguration_supported) {
    stagedConfigurationIssues.push('Update the source bridge before applying configuration changes.');
  }
  if (operation?.failure_code === 'force_stopping') {
    stagedConfigurationIssues.push('Waiting for Force stop confirmation before allowing Apply.');
  }
  if (operationBlocksInput) {
    configurationIssues.push(operation?.failure_message || 'Configuration change is in progress. Messages are disabled until the destination is ready.');
  }
  if (operationQuery.isLoading) configurationIssues.push('Checking for an in-progress configuration change before allowing messages.');
  if (operationQuery.isError) configurationIssues.push('Configuration operation state could not be verified. Refresh before sending.');

  // ---- The panel's Apply flow (useApplyAgentSettings.ts).
  const [cancelInstanceConfiguration] = useCancelInstanceConfigurationMutation();
  // New chats on this machine start on the provider and model last used there.
  const [saveLaunchRuntime] = useSaveLaunchRuntimeMutation();
  function rememberRuntime(to: { bridge_id: string; provider: string; provider_profile?: string; model: string; provider_group_id?: string; provider_group_strategy?: string }) {
    const next = launchRuntimeOf({ bridgeId: to.bridge_id, provider: to.provider, providerProfile: to.provider_profile, model: to.model, providerGroupId: to.provider_group_id, providerGroupStrategy: to.provider_group_strategy });
    const now = launchRuntimeOf({ ...currentConfig });
    // A change of connection or permissions alone is not a choice of model.
    if (next && !sameLaunchRuntime(next, now)) void saveLaunchRuntime(next);
  }
  const applyFlow = useApplyAgentSettings({
    instanceId: agentInstanceId,
    projectId: destinationProjectId,
    current: currentConfig,
    draft: draftConfig,
    revision: Number(instance?.configuration_revision || 0),
    launchEpoch: String((instance as any)?.launch_epoch || ''),
    running: runtimeStateFromStatus(runtimeStatus) === 'live',
    midTurn: isWorking,
    operation,
    labels: { bridgeLabel: bridgeLabelOf, providerLabel: providerLabelOf, groupLabel: groupLabelOf },
    // The footer shows the outcome; the Runtime card's inline message would repeat it.
    reconfigure: async (args) => { lastAction.current = null; const result = await lifecycle.reconfigure(args); setReconfigStatus(''); if (result.status === 'accepted') rememberRuntime(args); return result; },
    retry: async (args) => { lastAction.current = null; const result = await lifecycle.retry(args); setReconfigStatus(''); return result; },
    cancel: (args) => lifecycleResult('reconfigure', () => cancelInstanceConfiguration(args).unwrap()),
    refetchInstance: () => { if (!instanceQuery.isUninitialized) void instanceQuery.refetch(); },
    onAccepted: (accepted) => setAcceptedOperation(accepted),
  });
  function commitDraft(next: AgentConfig) {
    settingsEditedRef.current = true;
    setStagedBridgeId(next.bridgeId === instanceBridgeId ? null : next.bridgeId);
    setProvider(next.provider);
    setProviderProfile(next.providerProfile || next.provider);
    setModel(next.model);
    setStagedTransport(next.transport === instanceTransport ? null : next.transport);
    setStagedBypass(next.bypass === instanceBypass ? null : next.bypass);
    const nextGroup = next.providerGroupId || '';
    setStagedGroupId(nextGroup === instanceGroupId ? null : nextGroup);
    const nextStrategy = nextGroup ? next.providerGroupStrategy || '' : '';
    setStagedGroupStrategy(nextGroup && nextGroup === instanceGroupId && nextStrategy === instanceGroupStrategy ? null : nextStrategy);
  }
  function dispatchDraft(action: AgentDraftAction) {
    const next = reduceAgentDraft(draftConfig, action);
    if (action.type === 'bridge' && next.bridgeId !== draftConfig.bridgeId) setDraftBridgeCheck(next.bridgeId);
    if (next !== draftConfig) commitDraft(next);
  }
  /** The older pickers edit bridge, provider and model directly. */
  function stageSelection(next: { bridgeId: string; provider: string; providerProfile?: string; model: string }) {
    settingsEditedRef.current = true;
    setStagedBridgeId(next.bridgeId);
    setProvider(next.provider);
    setProviderProfile(next.providerProfile || next.provider);
    setModel(next.model);
  }
  // A picked bridge's provider status arrived: keep the provider if it is installed
  // there, else switch to the first installed one and its first model.
  useEffect(() => {
    if (!draftBridgeCheck || draftBridgeCheck !== destinationBridgeId || !draftProvidersQuery.currentData) return;
    setDraftBridgeCheck(null);
    const next = reconcileDraftProviders(draftConfig, draftProviderOptions);
    if (next !== draftConfig) commitDraft(next);
  }, [draftBridgeCheck, destinationBridgeId, draftProvidersQuery.currentData]); // eslint-disable-line react-hooks/exhaustive-deps

  // ---- Configuration intents: one idempotency key per request, replayed only after an ambiguous failure.
  const configurationIntent = useRef<{ signature: string; key: string } | null>(null);
  function configurationIntentKey(request: object) {
    const signature = JSON.stringify(request);
    if (configurationIntent.current?.signature !== signature) {
      configurationIntent.current = {
        signature,
        key: globalThis.crypto?.randomUUID?.() || `apply-${Date.now()}-${Math.random().toString(36).slice(2)}`,
      };
    }
    return configurationIntent.current.key;
  }
  function finishConfigurationIntent(result: LifecycleResult) {
    // Only ambiguous delivery may replay this intent. Acceptance identifies the
    // operation; applying again after it fails is a new attempt.
    if (result.status !== 'failed' || (result.httpStatus !== undefined && result.httpStatus < 500)) {
      configurationIntent.current = null;
    }
  }

  // ---- Runtime actions.
  // The Provider Group entry the last "Use this" restart names (its row shows the spinner).
  const [pickedEntryPosition, setPickedEntryPosition] = useState(-1);
  const forceActionBusy = !agentInstanceId || lifecycle.isPending('force_stop') || lifecycle.isPending('force_restart') ||
    lifecycle.isPending('reconfigure') || lifecycle.isPending('retry');
  const forceBridgeOffline = !isBridgeConnected(instanceBridge);
  async function toggleRuntime(onSending?: () => void) {
    if (!agentId || !agentInstanceId || runtimeActionBusy) return;
    onSending?.();
    lastAction.current = needsStart ? 'start' : 'stop';
    setReconfigStatus(needsStart ? 'Starting…' : 'Stopping…');
    await (needsStart
      ? lifecycle.start({ agentId, instanceId: agentInstanceId })
      : lifecycle.stop({ agentId, instanceId: agentInstanceId }));
  }
  // Answers once the bridge proved the process gone; a restart has then been launched.
  /** Stop is never refused for the agent's state: while it is starting, stopping or
   *  switching (or stuck there) an ordinary stop would be, so it force stops. */
  const stopNeedsForce = operationBlocksInput || isStarting || runtimeStopping || runtimeActionBusy;
  function stopRuntime(onSending?: () => void) {
    return stopNeedsForce ? forceRuntime('stop') : toggleRuntime(onSending);
  }

  async function forceRuntime(action: ForceAction) {
    if (forceActionBusy || forceBridgeOffline) return;
    lastAction.current = action === 'restart' ? 'force_restart' : 'force_stop';
    setReconfigStatus(action === 'restart' ? 'Force restarting…' : 'Force stopping…');
    const result = await lifecycle.forceReset({ agentId, instanceId: agentInstanceId, action });
    if (result.status === 'accepted') setReconfigStatus('');
  }
  async function restartRuntime() {
    if (!agentId || !agentInstanceId || runtimeActionBusy || needsStart) return;
    lastAction.current = 'restart';
    setPickedEntryPosition(-1);
    setReconfigStatus('Restarting…');
    const result = await lifecycle.restart({ agentId, instanceId: agentInstanceId });
    if (result.status === 'accepted') setReconfigStatus('');
  }
  /** Restart on one Provider Group entry, once (REQ-AGYQ-9). A stopped instance starts on it. */
  async function restartOnEntry(entry: ProviderGroupEntry) {
    if (!agentId || !agentInstanceId || runtimeActionBusy || runtimeStopping) return;
    lastAction.current = 'restart';
    setPickedEntryPosition(entry.position);
    setReconfigStatus('Restarting…');
    const result = await lifecycle.restart({ agentId, instanceId: agentInstanceId, preferredEntry: entry });
    if (result.status === 'accepted') setReconfigStatus('');
  }
  const pickingEntryPosition = lifecycle.isPending('restart') ? pickedEntryPosition : -1;
  function resetRuntimeConfiguration() {
    clearDraft();
    setProvider(instanceProvider);
    setProviderProfile(instanceProfile);
    setModel(instanceModel);
    setReconfigStatus('');
  }
  /** The older modal's Apply: bridge, provider and model, plus any staged connection or permissions. */
  async function applyReconfigure(fallback: { provider: string; model: string }, onSending?: () => void) {
    if (!agentInstanceId || runtimeActionBusy || stagedConfigurationIssues.length > 0) return;
    if (operation?.phase === 'recovery_required') {
      lastAction.current = null;
      setReconfigStatus('Retrying configuration change…');
      const result = await lifecycle.retry({
        instanceId: agentInstanceId,
        idempotency_key: operation.idempotency_key,
        expected_operation_revision: operation.revision,
      });
      if (result.status === 'accepted') {
        setAcceptedOperation(result.data);
        setReconfigStatus('');
      }
      return;
    }
    const nextProvider = provider || fallback.provider;
    const nextModel = model || fallback.model;
    if (!nextProvider || !nextModel) {
      setReconfigStatus('Choose a provider and model first.');
      return;
    }
    if (draftApplyBlocked) {
      setReconfigStatus(draftApplyBlocked.message);
      return;
    }
    // Send the connection and permissions only when they change.
    const draftExtras = {
      ...(draftConfig.transport !== instanceTransport ? { runtime_transport: draftConfig.transport } : {}),
      ...(draftConfig.bypass !== instanceBypass ? { permission_mode: draftConfig.bypass ? 'yolo' as const : 'ask' as const } : {}),
    };
    onSending?.();
    lastAction.current = null;
    setReconfigStatus(`Applying configuration on ${bridgeLabel || instanceBridgeId || 'this bridge'}…`);
    const expected_revision = Number(instance?.configuration_revision || 0);
    const result = await lifecycle.reconfigure({
      instanceId: agentInstanceId,
      bridge_id: destinationBridgeId,
      project_id: destinationProjectId,
      provider: nextProvider,
      provider_profile: effectiveProfile,
      model: nextModel,
      ...draftExtras,
      expected_revision,
      idempotency_key: configurationIntentKey({
        instanceId: agentInstanceId, bridge_id: destinationBridgeId, project_id: destinationProjectId,
        provider: nextProvider, provider_profile: effectiveProfile, model: nextModel, ...draftExtras,
        expected_revision,
      }),
    });
    finishConfigurationIntent(result);
    if (result.status === 'accepted') {
      rememberRuntime({ bridge_id: destinationBridgeId, provider: nextProvider, provider_profile: effectiveProfile, model: nextModel });
      setAcceptedOperation(result.data);
      setReconfigStatus('');
    }
  }
  async function togglePermissionBypass(bypass: boolean, onSending?: () => void) {
    if (!agentInstanceId || !instance || runtimeActionBusy) return;
    onSending?.();
    lastAction.current = null;
    setReconfigStatus(bypass ? 'Requesting permission bypass…' : 'Requesting permission approvals…');
    const request = permissionToggleRequest({ ...instance, agent_instance_id: agentInstanceId }, bypass, '');
    const result = await lifecycle.reconfigure({ ...request, idempotency_key: configurationIntentKey(request) });
    finishConfigurationIntent(result);
    if (result.status === 'accepted') {
      setAcceptedOperation(result.data);
      setReconfigStatus('');
    }
  }

  const pendingReconfig = selectionChangesConfig || draftChanges.length > 0 || operation?.phase === 'recovery_required';

  return {
    agentInstanceId, agentId, instanceQuery, instance, projectId, projectQuery,
    instanceProvider, instanceModel, instanceProfile, instanceBridgeId, instanceTransport, instanceBypass,
    runtimeStatus, startupStatus, isStarting, activityStatus, isWorking,
    needsStart, runtimeStopping, runtimeActionBusy,
    lifecycle, reconfigStatus, setReconfigStatus, lastResult,
    bridgesQuery, bridges, instanceBridge, instanceProviders, bridgeLabel, currentCaps, caps,
    destinationBridgeId, destinationProjectId, destinationBridge, destination,
    operationQuery, operation, operationInFlight, operationBlocksInput, acceptedOperation,
    provider, providerProfile, model, effectiveProvider, effectiveProfile, effectiveModel, selectionChangesConfig,
    currentConfig, draftConfig, draftProviderOptions, draftProvidersLoaded, draftChanges, draftApplyBlocked,
    bridgeLabelOf, providerLabelOf, groupLabelOf,
    instanceGroupId, instanceGroupStrategy, providerGroups, providerGroupsQuery,
    refreshDraftModels, refreshingModels: refreshModelsState.isLoading, draftRefreshError,
    fixDraftConnection, fixPending, draftFixError,
    configurationIssues, stagedConfigurationIssues,
    applyFlow, dispatchDraft, stageSelection, pendingReconfig,
    forceActionBusy, forceBridgeOffline, toggleRuntime, stopRuntime, restartRuntime, restartOnEntry, pickingEntryPosition, forceRuntime, resetRuntimeConfiguration,
    applyReconfigure, togglePermissionBypass,
  };
}

export type AgentRuntimeConfig = ReturnType<typeof useAgentRuntimeConfig>;
