/**
 * ProviderGroupStatus — a Provider Group (REQ-PG-6) as it stands on one bridge: its
 * strategy, its entries in order, the entry an instance runs on now, and the entries
 * the next launch would skip (cooldowns after an auth/quota failover, ACP not ready).
 *
 * The rows come from the group; the per-bridge state from resolve-preview (the same
 * selection a launch runs, without launching). Shared by the agent runtime pane (an
 * instance on a group) and the Providers page (a group's validity on a bridge).
 */
import { useState } from 'react';
import { Badge, Button, Icon, Modal, Spinner, Text } from '@ui';
import { providerDisplayName } from '../agentSettings/RuntimeSection';
import { apiErrorText } from '../../api/cookieFetch';
import { isRuntimeTransport, runtimeTransportTraits } from '../../api/runtimeTransport';
import {
  useClearProviderGroupCooldownsMutation,
  usePreviewProviderGroupQuery,
  type ProviderGroup,
  type ProviderGroupEntry,
  type ProviderGroupSkip,
} from '../../api/endpoints/providerGroups';
import {
  activeEntryPosition,
  orderedEntries,
  providerGroupClearArgs,
  providerGroupClearNote,
  providerGroupEntryLabel,
  providerGroupSkipText,
  providerGroupSummaryLine,
  providerGroupSwitchNotice,
  skipIsFailover,
} from './providerGroupChoice';

export interface ProviderGroupActiveRun {
  provider: string;
  provider_profile?: string;
  model: string;
  /** The launch's transport ('pty' | 'acp'). */
  runtime_transport?: string;
}

export interface ProviderGroupStatusView {
  /** Position of the entry the instance runs on (-1: none / not on the group). */
  activePosition: number;
  /** Position the next launch would pick (-1: none valid). */
  nextPosition: number;
  skipped: Map<number, ProviderGroupSkip>;
  /** An entry faulted (auth/quota/rate/model) on this bridge and is cooling down. */
  failover: boolean;
  /** The active (or next) entry wanted ACP and runs on PTY instead. */
  acpFallback: boolean;
  acpFallbackReason: string;
  noValidEntry: boolean;
}

/** The view model behind the component (unit-tested). */
export function providerGroupStatusView(
  group: Pick<ProviderGroup, 'entries'>,
  preview: any,
  active: ProviderGroupActiveRun | null,
): ProviderGroupStatusView {
  const skipped = new Map<number, ProviderGroupSkip>();
  for (const skip of (preview?.skipped || []) as ProviderGroupSkip[]) skipped.set(skip.position, skip);
  const activePosition = active ? activeEntryPosition(group, active) : -1;
  const noValidEntry = Boolean(preview?.noValidEntry);
  const selected = !noValidEntry && preview?.selected ? preview.selected : null;
  const nextPosition = selected ? Number(selected.position) : -1;
  const activeEntry = orderedEntries(group).find((e) => e.position === activePosition);
  const activeWantsAcp = runtimeTransportTraits(activeEntry?.transport).acpRuntime;
  const activeTransport = String(active?.runtime_transport || '').toLowerCase();
  const activeOnPty = isRuntimeTransport(activeTransport) && !runtimeTransportTraits(activeTransport).acpRuntime;
  const selectedFallback = Boolean(selected?.acp_fallback) && (activePosition < 0 || nextPosition === activePosition);
  return {
    activePosition,
    nextPosition,
    skipped,
    failover: [...skipped.values()].some(skipIsFailover),
    acpFallback: (activeWantsAcp && activeOnPty) || selectedFallback,
    acpFallbackReason: selectedFallback ? String(selected?.acp_fallback_reason || '') : '',
    noValidEntry,
  };
}

export interface ProviderGroupRunArgs {
  group: ProviderGroup | undefined;
  bridgeId: string;
  agentId?: string;
  strategy?: string;
  active?: ProviderGroupActiveRun | null;
  /** Skip the per-bridge preview (nothing to show). */
  skip?: boolean;
}

export interface ProviderGroupRunState {
  view: ProviderGroupStatusView | null;
  /** "Switched from Codex: quota" ('' when the run did not fail over). */
  switchNotice: string;
  /** The run is on a fallback: an earlier model faulted, or ACP fell back to PTY. */
  failover: boolean;
}

/** The notice text for a run state: the switch first, else the PTY fallback. */
export function providerGroupRunNoticeText(state: Pick<ProviderGroupRunState, 'switchNotice' | 'view'>): string {
  if (state.switchNotice) return state.switchNotice;
  if (state.view?.acpFallback) return 'Running in PTY: ACP is not ready';
  return '';
}

/** A group-backed run's failover state on its bridge (resolve-preview for this agent). */
export function providerGroupRunState(group: Pick<ProviderGroup, 'entries'> | undefined, preview: any, active: ProviderGroupActiveRun | null): ProviderGroupRunState {
  if (!group || !preview) return { view: null, switchNotice: '', failover: false };
  const view = providerGroupStatusView(group, preview, active);
  const switchNotice = providerGroupSwitchNotice(group, [...view.skipped.values()], view.activePosition, providerDisplayName);
  return { view, switchNotice, failover: Boolean(switchNotice) || view.acpFallback };
}

export function useProviderGroupRunState(args: ProviderGroupRunArgs): ProviderGroupRunState {
  const groupId = args.group?.provider_group_id || '';
  const previewQuery = usePreviewProviderGroupQuery(
    { groupId, bridgeId: args.bridgeId, agentId: args.agentId, strategy: args.strategy || undefined },
    { skip: args.skip || !groupId || !args.bridgeId },
  );
  return providerGroupRunState(args.group, args.skip ? undefined : previewQuery.data, args.active || null);
}

/** The amber note under a group-backed run's model ("Switched from Codex: quota"). */
export function ProviderGroupRunNotice(props: ProviderGroupRunArgs & { 'data-debug-id'?: string }) {
  const state = useProviderGroupRunState(props);
  const text = providerGroupRunNoticeText(state);
  if (!text) return null;
  return (
    <Text role="caption" className="flex items-center gap-1.5 text-warning" data-debug-id={props['data-debug-id'] || 'provider-group-run-notice'}>
      <Icon name="refresh" size="sm" className="shrink-0" />
      {text}
    </Text>
  );
}

export interface ProviderGroupStatusProps {
  group: ProviderGroup;
  bridgeId: string;
  bridgeLabel?: string;
  agentId?: string;
  /** The strategy this placement uses ('' = the group's own). */
  strategy?: string;
  /** The running instance's active entry, when it runs on this group. */
  active?: ProviderGroupActiveRun | null;
  providerLabel?: (provider: string) => string;
  /** Skip the per-bridge preview (no bridge, or not shown). */
  skipPreview?: boolean;
  /** Repeat the group's name in the header (off where a card already titles it). */
  showName?: boolean;
  touch?: boolean;
  /**
   * Restart the instance on this entry once (REQ-AGYQ-9): shown as "Use this" on
   * every entry that is not active and can launch. Absent: no action (Providers page).
   */
  onUseEntry?: (entry: ProviderGroupEntry) => void;
  /** A runtime action is in flight: "Use this" is disabled. */
  useEntryDisabled?: boolean;
  /** Position whose "Use this" restart is in flight (-1: none). */
  useEntryPending?: number;
  /** A turn is running: "Use this" asks first, since the restart stops it. */
  confirmUseEntry?: boolean;
  'data-debug-id'?: string;
}

/** Skip reasons a pick can override: a cooldown (the pick's point), ACP not ready (it runs in PTY). */
const PICKABLE_SKIPS = new Set(['cooling_down', 'acp_not_ready', 'excluded']);

/** "Use this" is offered on an entry that is not the active one and could launch on this bridge. */
export function providerGroupEntryPickable(isActive: boolean, skip?: ProviderGroupSkip): boolean {
  return !isActive && (!skip || PICKABLE_SKIPS.has(skip.reason));
}

export const USE_ENTRY_TURN_NOTE = 'A turn is running. Restarting on this entry stops it now.';

export function EntryRow({ entry, label, isActive, isNext, skip, onClear, clearing, touch, onUse, using = false, useDisabled = false }: {
  entry: ProviderGroupEntry; label: string; isActive: boolean; isNext: boolean;
  skip?: ProviderGroupSkip; onClear?: () => void; clearing: boolean; touch: boolean;
  /** Restart on this entry (shown only when the entry is pickable). */
  onUse?: () => void; using?: boolean; useDisabled?: boolean;
}) {
  const retry = Boolean(skip && skip.reason === 'cooling_down' && onClear);
  const pick = Boolean(onUse && providerGroupEntryPickable(isActive, skip));
  return (
    <li
      data-debug-id={`provider-group-entry-${entry.position}`}
      className={`flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 rounded-[var(--radius-sm)] px-2 py-1.5 ${isActive ? 'bg-accent-soft' : ''} ${touch ? 'min-h-11' : 'min-h-9'}`}
    >
      <Text as="span" role="caption" tone="muted" className="w-5 shrink-0 text-right tabular-nums">{entry.position + 1}</Text>
      <Text as="span" role="body-sm" className={`min-w-[10rem] flex-1 break-words ${skip ? 'text-muted' : 'text-primary'}`}>{label}</Text>
      {isActive ? <Badge tone="info" data-debug-id="provider-group-active-badge">Active</Badge> : null}
      {!isActive && isNext ? <Badge tone="neutral">Next</Badge> : null}
      {skip ? <Badge tone={skipIsFailover(skip) ? 'warning' : 'neutral'}>{providerGroupSkipText(skip)}</Badge> : null}
      {retry || pick ? (
        // The row's actions wrap together, so a narrow row keeps them side by side.
        <span className="ml-auto flex shrink-0 flex-wrap items-center gap-1">
          {retry ? (
            <Button variant="ghost" size="sm" loading={clearing} onClick={onClear}
              data-debug-id={`provider-group-entry-${entry.position}-retry`} className={touch ? 'min-h-11' : ''}
              leading={clearing ? undefined : <Icon name="refresh" size="sm" />}>
              Retry now
            </Button>
          ) : null}
          {pick ? (
            <Button variant="ghost" size="sm" loading={using} disabled={useDisabled && !using} onClick={onUse}
              data-debug-id={`provider-group-entry-${entry.position}-use`} className={touch ? 'min-h-11' : ''}
              aria-label={`Use ${label}`}
              leading={using ? undefined : <Icon name="play" size="sm" />}>
              Use this
            </Button>
          ) : null}
        </span>
      ) : null}
    </li>
  );
}

export function ProviderGroupStatus(props: ProviderGroupStatusProps) {
  const { group, bridgeId, active = null, touch = false } = props;
  const previewQuery = usePreviewProviderGroupQuery(
    { groupId: group.provider_group_id, bridgeId, agentId: props.agentId, strategy: props.strategy || undefined },
    { skip: props.skipPreview || !bridgeId },
  );
  const [clearCooldowns, clearState] = useClearProviderGroupCooldownsMutation();
  // The entry a "Use this" is waiting to confirm (a turn is running).
  const [confirming, setConfirming] = useState<ProviderGroupEntry | null>(null);
  const onUseEntry = props.onUseEntry;
  const pickEntry = (entry: ProviderGroupEntry) => {
    if (!onUseEntry) return;
    if (props.confirmUseEntry) setConfirming(entry);
    else onUseEntry(entry);
  };
  const view = providerGroupStatusView(group, previewQuery.data, active);
  const entries = orderedEntries(group);
  const label = (e: ProviderGroupEntry) => providerGroupEntryLabel(e, props.providerLabel);
  const where = props.bridgeLabel || bridgeId;
  return (
    <div className="flex min-w-0 flex-col gap-2" data-debug-id={props['data-debug-id'] || 'provider-group-status'}>
      <div className="flex min-w-0 flex-wrap items-center gap-2">
        {props.showName !== false ? <>
          <Icon name="layers" size="sm" className="shrink-0 text-muted" />
          <Text as="span" role="body-sm" className="min-w-0 truncate text-primary">{group.name}</Text>
          <Text as="span" role="caption" tone="muted">{providerGroupSummaryLine(group, props.strategy)}</Text>
        </> : null}
        {view.failover ? <Badge tone="warning" data-debug-id="provider-group-failover-badge">Failover</Badge> : null}
        {view.acpFallback ? <Badge tone="warning" data-debug-id="provider-group-acp-fallback-badge">PTY fallback</Badge> : null}
        {previewQuery.isFetching ? <Spinner size="sm" /> : null}
      </div>
      {active && view.activePosition >= 0 ? (
        <Text role="caption" tone="muted" data-debug-id="provider-group-active-line">
          Running on {providerGroupEntryLabel({ provider: active.provider, provider_profile: active.provider_profile || '', model: active.model, transport: '' }, props.providerLabel)}
          {active.runtime_transport ? ` · ${String(active.runtime_transport).toUpperCase()}` : ''}
        </Text>
      ) : null}
      <ol className="flex min-w-0 flex-col gap-0.5" aria-label={`${group.name} entries`}>
        {entries.map((entry) => {
          const skip = view.skipped.get(entry.position);
          const clearArgs = bridgeId ? providerGroupClearArgs(bridgeId, entry, skip) : null;
          const clearing = clearState.isLoading && JSON.stringify(clearState.originalArgs) === JSON.stringify(clearArgs);
          return (
            <EntryRow key={entry.position} entry={entry} label={label(entry)} touch={touch}
              isActive={entry.position === view.activePosition} isNext={entry.position === view.nextPosition}
              skip={skip} clearing={clearing}
              onClear={clearArgs ? () => void clearCooldowns(clearArgs) : undefined}
              onUse={onUseEntry ? () => pickEntry(entry) : undefined}
              using={props.useEntryPending === entry.position} useDisabled={props.useEntryDisabled} />
          );
        })}
      </ol>
      {view.noValidEntry ? (
        <Text role="caption" tone="danger" data-debug-id="provider-group-no-valid-entry">
          No entry can launch on {where} right now.
        </Text>
      ) : null}
      {view.acpFallback && view.acpFallbackReason ? (
        <Text role="caption" tone="muted">ACP is not ready ({view.acpFallbackReason.replaceAll('_', ' ')}), so this entry runs in PTY.</Text>
      ) : null}
      {previewQuery.isError ? <Text role="caption" tone="danger">{apiErrorText(previewQuery.error, 'Could not check this group on the bridge.')}</Text> : null}
      {clearState.isError ? <Text role="caption" tone="danger">{apiErrorText(clearState.error, 'Could not clear the cooldown.')}</Text> : null}
      {onUseEntry ? (
        <Modal
          open={confirming !== null}
          onOpenChange={(open) => { if (!open) setConfirming(null); }}
          title={confirming ? `Restart on ${label(confirming)}?` : 'Restart on this entry?'}
          size="sm"
          data-debug-id="provider-group-use-confirm"
        >
          <Modal.Body>
            <Text role="body-sm" tone="muted">{USE_ENTRY_TURN_NOTE}</Text>
          </Modal.Body>
          <Modal.Footer>
            <Button variant="ghost" data-debug-id="provider-group-use-cancel" className={touch ? 'min-h-11' : ''} onClick={() => setConfirming(null)}>
              Cancel
            </Button>
            <Button
              variant="primary"
              data-debug-id="provider-group-use-confirm-button"
              className={touch ? 'min-h-11' : ''}
              onClick={() => {
                const entry = confirming;
                setConfirming(null);
                if (entry) onUseEntry(entry);
              }}
            >
              Restart
            </Button>
          </Modal.Footer>
        </Modal>
      ) : null}
      {clearState.isSuccess && providerGroupClearNote(clearState.data?.cleared) ? (
        <Text role="caption" tone="muted" data-debug-id="provider-group-clear-note">{providerGroupClearNote(clearState.data?.cleared)}</Text>
      ) : null}
    </div>
  );
}

export default ProviderGroupStatus;

/** "Fast coding · Sonnet 4.5": the one-line summary of a group-backed run. */
export function providerGroupRunLine(groupName: string, model: string): string {
  return `${groupName} · ${model || 'default model'}`;
}

/**
 * The one-line summary of a group-backed instance for lists (Live instances, Home):
 * the group name and the model it runs on now, with a warning mark when it failed over.
 */
export function ProviderGroupRunSummary({ instance, groups, 'data-debug-id': debugId }: {
  instance: { agent_id?: string; bridge_id?: string; provider?: string; provider_profile?: string; model?: string; runtime_transport?: string; provider_group_id?: string; provider_group_strategy?: string };
  groups: ProviderGroup[] | undefined;
  'data-debug-id'?: string;
}) {
  const groupId = String(instance.provider_group_id || '');
  const group = groupId ? (groups || []).find((g) => g.provider_group_id === groupId) : undefined;
  const state = useProviderGroupRunState({
    group, bridgeId: String(instance.bridge_id || ''), agentId: instance.agent_id, strategy: instance.provider_group_strategy,
    active: instance.provider ? { provider: instance.provider, provider_profile: instance.provider_profile, model: String(instance.model || ''), runtime_transport: instance.runtime_transport } : null,
    skip: !group || !instance.provider,
  });
  if (!groupId) return null;
  const notice = providerGroupRunNoticeText(state);
  return (
    <Badge data-debug-id={debugId} title={notice || undefined}>
      <span className="inline-flex min-w-0 items-center gap-1">
        <Icon name="layers" size="sm" className="shrink-0 text-muted" />
        <span className="min-w-0 truncate">{providerGroupRunLine(group?.name || 'Provider group', String(instance.model || ''))}</span>
        {state.failover ? <span className="inline-flex shrink-0 text-warning"><Icon name="refresh" size="sm" /><span className="sr-only">{notice}</span></span> : null}
      </span>
    </Badge>
  );
}
