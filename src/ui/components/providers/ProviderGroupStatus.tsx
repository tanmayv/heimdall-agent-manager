/**
 * ProviderGroupStatus — a Provider Group (REQ-PG-6) as it stands on one bridge: its
 * strategy, its entries in order, the entry an instance runs on now, and the entries
 * the next launch would skip (cooldowns after an auth/quota failover, ACP not ready).
 *
 * The rows come from the group; the per-bridge state from resolve-preview (the same
 * selection a launch runs, without launching). Shared by the agent runtime pane (an
 * instance on a group) and the Providers page (a group's validity on a bridge).
 */
import { Badge, Button, Icon, Spinner, Text } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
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
  providerGroupEntryLabel,
  providerGroupSkipText,
  providerGroupSummaryLine,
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
  const activeWantsAcp = activeEntry?.transport === 'acp';
  const activeOnPty = String(active?.runtime_transport || '').toLowerCase() === 'pty';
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
  'data-debug-id'?: string;
}

function EntryRow({ entry, label, isActive, isNext, skip, onClear, clearing, touch }: {
  entry: ProviderGroupEntry; label: string; isActive: boolean; isNext: boolean;
  skip?: ProviderGroupSkip; onClear?: () => void; clearing: boolean; touch: boolean;
}) {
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
      {skip && skip.reason === 'cooling_down' && onClear ? (
        <Button variant="ghost" size="sm" loading={clearing} onClick={onClear}
          data-debug-id={`provider-group-entry-${entry.position}-retry`} className={touch ? 'min-h-11' : ''}
          leading={clearing ? undefined : <Icon name="refresh" size="sm" />}>
          Retry now
        </Button>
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
          const clearing = clearState.isLoading && clearState.originalArgs?.provider === entry.provider
            && (clearState.originalArgs?.model || '') === entry.model;
          return (
            <EntryRow key={entry.position} entry={entry} label={label(entry)} touch={touch}
              isActive={entry.position === view.activePosition} isNext={entry.position === view.nextPosition}
              skip={skip} clearing={clearing}
              onClear={bridgeId ? () => void clearCooldowns({ bridge_id: bridgeId, provider: entry.provider, provider_profile: entry.provider_profile || undefined, model: entry.model || undefined }) : undefined} />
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
    </div>
  );
}

export default ProviderGroupStatus;
