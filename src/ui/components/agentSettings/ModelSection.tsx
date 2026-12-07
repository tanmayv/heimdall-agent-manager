/**
 * ModelSection — section 3 "Model" of the Agent settings panel (see DESIGN.md).
 *
 * Scoped to the DRAFT bridge: a provider radiogroup (mark, name, "Installed · v<ver>"
 * or "Not installed on <bridge>", disabled), then a full-width Select "Model for
 * <Provider> on <bridge>" listing that provider's discovered models ("default" reads
 * "default (provider picks)"). The header's ghost "Checked <time>" button
 * re-runs model discovery on the draft bridge (refreshBridgeModels) and shows
 * "Checking models…" with a spinner while it runs. Edits the draft only.
 *
 * Provider Groups (REQ-PG-6): the user's groups are listed in the same picker under
 * GROUPS, above the PROVIDERS rows, with a "Manage groups" link. Picking one swaps
 * the Model select for a Strategy select and shows the group's models (the Hub picks
 * one at launch); picking a provider again returns to the plain provider + model
 * choice. While the instance runs on the group, the card names the group with
 * "Now on <Provider> · <Model>" and an amber note when it failed over.
 */
import ProviderIcon from '../providers/ProviderIcon';
import React, { useId } from 'react';
import { Button, Icon, Select, Text } from '@ui';
import { AgentPanelSection } from './AgentSettingsPanel';
import { modelOptionLabel, providerStatusLine, type ProviderOption } from './agentSettingsDraft';
import { radioGroupKeyDown, radioTabStop } from './radioGroup';
import type { ProviderGroup } from '../../api/endpoints/providerGroups';
import { ProviderBadge, ProviderGroupStack } from '../providers/ProviderStack';
import { ManageGroupsLink } from '../providers/ProviderGroupPicker';
import { providerDisplayName } from './RuntimeSection';
import {
  PROVIDER_GROUPS_HEADING,
  PROVIDERS_HEADING,
  providerGroupIdFromValue,
  providerGroupStrategyOptions,
  providerGroupSummaryLine,
  providerGroupValue,
} from '../providers/providerGroupChoice';

export interface ModelSectionProps {
  providers: ProviderOption[];
  /** Provider status for the draft bridge has answered (or failed). */
  loaded: boolean;
  /** The draft's provider (profile id). */
  selectedProvider: string;
  selectedModel: string;
  bridgeLabel: string;
  onSelectProvider: (id: string) => void;
  onSelectModel: (model: string) => void;
  onRefresh: () => void;
  refreshing: boolean;
  /** ISO time of the last model check on this bridge. */
  checkedAt: string | null;
  /** The last refresh failed: the hub's message. */
  refreshError?: string;
  disabled?: boolean;
  touch?: boolean;
  /** The user's Provider Groups, listed after the providers (none: the section is unchanged). */
  groups?: ProviderGroup[];
  /** The draft's group ('' = the provider above). */
  selectedGroupId?: string;
  /** The draft's strategy override ('' = the group's own). */
  selectedGroupStrategy?: string;
  onSelectGroup?: (groupId: string) => void;
  onSelectGroupStrategy?: (strategy: string) => void;
  /** Shown under the strategy when a group is chosen (its entries and active entry). */
  groupStatus?: React.ReactNode;
  /** The model the instance runs on now, while it runs on the chosen group. */
  groupNowOn?: { provider: string; model: string } | null;
  /** Under the card: the run's failover note ("Switched from Codex: quota"). */
  groupNotice?: React.ReactNode;
}

// Row marks for the known providers (Codex and Claude Code would both read "C");
// any other provider shows the first letter of its name.
const PROVIDER_MARKS: Record<string, string> = { claude: 'C', codex: 'X', gemini: 'G', copilot: 'P', opencode: 'O' };

export function providerMark(option: Pick<ProviderOption, 'provider' | 'label'>): string {
  return PROVIDER_MARKS[option.provider] || option.label.charAt(0).toUpperCase() || '?';
}

/** The provider's logo from the Hub's catalog, or its letter until (or unless) there is one. */
function ProviderMark({ option, size }: { option?: Pick<ProviderOption, 'provider' | 'label'>; size: number }) {
  const letter = (
    <span aria-hidden="true" style={{ width: size, height: size }}
      className={`inline-flex shrink-0 items-center justify-center rounded-[var(--radius-sm)] bg-neutral-soft font-semibold text-primary ${size > 20 ? 'text-caption' : 'text-[11px]'}`}>
      {option ? providerMark(option) : '?'}
    </span>
  );
  if (!option?.provider) return letter;
  return (
    <span aria-hidden="true" style={{ width: size, height: size }} className="inline-flex shrink-0 items-center justify-center">
      <ProviderIcon provider={option.provider} size={Math.round(size * 0.8)} fallback={letter} />
    </span>
  );
}

/** "7:30 PM" in the viewer's locale ('' for an unknown time). */
export function formatCheckedTime(iso: string | null | undefined): string {
  const ms = Date.parse(String(iso || ''));
  if (!Number.isFinite(ms)) return '';
  return new Date(ms).toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
}

export function ModelSection(props: ModelSectionProps) {
  const { providers, selectedProvider, selectedModel, bridgeLabel, disabled = false, touch = false } = props;
  const selectId = useId();
  const groups = props.onSelectGroup ? props.groups || [] : [];
  const selectedGroup = groups.find((g) => g.provider_group_id === props.selectedGroupId);
  // A group the list does not hold (still loading, or deleted) still reads as chosen.
  const groupChosen = Boolean(props.selectedGroupId);
  const selectedValue = groupChosen ? providerGroupValue(props.selectedGroupId!) : selectedProvider;
  const items = [
    ...groups.map((g) => ({ value: providerGroupValue(g.provider_group_id), disabled })),
    ...providers.map((p) => ({ value: p.id, disabled: disabled || !p.installed })),
  ];
  const tabStop = radioTabStop(items, selectedValue);
  const [providersOpen, setProvidersOpen] = React.useState(false);
  const select = (id: string) => {
    const item = items.find((i) => i.value === id);
    if (!item || item.disabled) return;
    const groupId = providerGroupIdFromValue(id);
    if (groupId) { if (groupId !== props.selectedGroupId) props.onSelectGroup?.(groupId); }
    else if (id !== selectedProvider || groupChosen) props.onSelectProvider(id);
    setProvidersOpen(false);
  };
  const current = groupChosen ? undefined : providers.find((p) => p.id === selectedProvider);
  const providerName = current?.label || selectedProvider || 'the provider';
  const models = current?.models || [];
  // The draft's model stays listed even when this bridge did not report it (e.g. the
  // running model before discovery), so the Select never shows a blank value.
  const modelValues = selectedModel && !models.includes(selectedModel) ? [selectedModel, ...models] : models;
  const checked = formatCheckedTime(props.checkedAt);

  const refresh = (
    <Button
      variant="ghost"
      size="sm"
      data-debug-id="agent-panel-model-refresh"
      className={touch ? 'min-h-11' : ''}
      leading={props.refreshing ? undefined : <Icon name="refresh" size="sm" />}
      loading={props.refreshing}
      disabled={disabled || !bridgeLabel}
      onClick={props.onRefresh}
    >
      {props.refreshing ? 'Checking models…' : checked ? `Checked ${checked}` : 'Refresh'}
    </Button>
  );

  return (
    <AgentPanelSection id="model" label="Model" trailing={refresh}>
      {providers.length === 0 && groups.length === 0 ? (
        <Text role="body-sm" tone="muted" data-debug-id="agent-panel-model-empty">
          {props.loaded ? `No providers found on ${bridgeLabel}.` : 'Checking providers…'}
        </Text>
      ) : (
        <>
          <button
            type="button"
            aria-expanded={providersOpen}
            aria-controls={`${selectId}-providers`}
            data-debug-id="agent-panel-model-provider-picker"
            disabled={disabled}
            onClick={() => setProvidersOpen((v) => !v)}
            className={`flex w-full items-center gap-3 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 text-left hover:border-strong focus-visible:outline-none focus-visible:shadow-focus disabled:opacity-[0.45] ${touch ? 'min-h-12' : 'min-h-11'}`}
          >
            {groupChosen ? (
              props.groupNowOn ? <ProviderBadge provider={props.groupNowOn.provider} size={24} />
                : selectedGroup?.entries?.length ? <ProviderGroupStack group={selectedGroup} size={20} />
                : (
                  <span aria-hidden="true" className="inline-flex h-6 w-6 shrink-0 items-center justify-center rounded-[var(--radius-sm)] bg-neutral-soft text-primary">
                    <Icon name="layers" size="sm" />
                  </span>
                )
            ) : <ProviderMark option={current} size={24} />}
            {groupChosen ? (
              <span className="flex min-w-0 flex-1 flex-col py-1.5">
                <Text as="span" role="body" className="truncate text-primary" data-debug-id="agent-panel-model-group-name">{selectedGroup?.name || 'Provider group'}</Text>
                <Text as="span" role="caption" tone="muted" className="truncate" data-debug-id="agent-panel-model-group-now-on">
                  {props.groupNowOn
                    ? `Now on ${providerDisplayName(props.groupNowOn.provider)} · ${props.groupNowOn.model || 'default model'}`
                    : selectedGroup ? providerGroupSummaryLine(selectedGroup, props.selectedGroupStrategy) : ''}
                </Text>
              </span>
            ) : (
              <Text as="span" role="body" className="min-w-0 flex-1 truncate text-primary">
                {current?.label || 'Choose a provider'}
              </Text>
            )}
            {!groupChosen && current?.version ? <Text as="span" role="caption" tone="muted" className="shrink-0">v{String(current.version).replace(/^v/, '')}</Text> : null}
            <Icon name={providersOpen ? 'chevron-up' : 'chevron-down'} size={14} className="shrink-0 text-faint" />
          </button>
          <div
            id={`${selectId}-providers`}
            hidden={!providersOpen}
            role="radiogroup"
            aria-label={`Provider on ${bridgeLabel}`}
            onKeyDown={radioGroupKeyDown(items, selectedValue, select)}
            className={providersOpen ? 'flex flex-col' : 'hidden'}
          >
            {groups.length ? (
              <Text as="span" role="caption" tone="muted" className="px-3 pb-1 pt-2 uppercase tracking-wide" data-debug-id="agent-panel-model-groups-heading">{PROVIDER_GROUPS_HEADING}</Text>
            ) : null}
            {groups.map((group) => {
              const value = providerGroupValue(group.provider_group_id);
              const isChecked = group.provider_group_id === props.selectedGroupId;
              return (
                <div
                  key={value}
                  role="radio"
                  aria-checked={isChecked}
                  aria-disabled={disabled || undefined}
                  tabIndex={value === tabStop ? 0 : -1}
                  data-radio-value={value}
                  data-debug-id={`agent-panel-model-group-${group.provider_group_id}`}
                  onClick={() => select(value)}
                  onKeyDown={(event) => {
                    if (event.key === ' ' || event.key === 'Enter') {
                      event.preventDefault();
                      select(value);
                    }
                  }}
                  className={[
                    'flex items-center gap-2.5 rounded-[var(--radius-sm)] px-3 outline-none focus-visible:shadow-focus',
                    touch ? 'min-h-11' : 'min-h-9',
                    disabled ? 'cursor-not-allowed opacity-[0.45]' : 'cursor-pointer hover:bg-neutral-soft',
                  ].join(' ')}
                >
                  <ProviderGroupStack group={group} size={18} />
                  <Text as="span" role="body-sm" className="min-w-0 flex-1 truncate text-primary">{group.name}</Text>
                  <Text as="span" role="caption" tone="muted" className="shrink-0 truncate">{providerGroupSummaryLine(group)}</Text>
                  <span className="w-4 shrink-0">{isChecked ? <Icon name="check" size="sm" className="text-accent" /> : null}</span>
                </div>
              );
            })}
            {groups.length ? (
              <Text as="span" role="caption" tone="muted" className="px-3 pb-1 pt-2 uppercase tracking-wide" data-debug-id="agent-panel-model-providers-heading">{PROVIDERS_HEADING}</Text>
            ) : null}
            {providers.map((option) => {
              const isChecked = !groupChosen && option.id === selectedProvider;
              const rowDisabled = disabled || !option.installed;
              return (
                <div
                  key={option.id}
                  role="radio"
                  aria-checked={isChecked}
                  aria-disabled={rowDisabled || undefined}
                  tabIndex={option.id === tabStop ? 0 : -1}
                  data-radio-value={option.id}
                  data-debug-id={`agent-panel-model-provider-${option.id}`}
                  onClick={() => select(option.id)}
                  onKeyDown={(event) => {
                    if (event.key === ' ' || event.key === 'Enter') {
                      event.preventDefault();
                      select(option.id);
                    }
                  }}
                  className={[
                    'flex items-center gap-2.5 rounded-[var(--radius-sm)] px-3 outline-none focus-visible:shadow-focus',
                    touch ? 'min-h-11' : 'min-h-9',
                    rowDisabled ? 'cursor-not-allowed opacity-[0.45]' : 'cursor-pointer hover:bg-neutral-soft',
                  ].filter(Boolean).join(' ')}
                >
                  <ProviderMark option={option} size={20} />
                  <Text as="span" role="body-sm" className="min-w-0 flex-1 truncate text-primary">{option.label}</Text>
                  <Text as="span" role="caption" tone="muted" className="shrink-0 truncate">{providerStatusLine(option, bridgeLabel)}</Text>
                  <span className="w-4 shrink-0">{isChecked ? <Icon name="check" size="sm" className="text-accent" /> : null}</span>
                </div>
              );
            })}
            {props.onSelectGroup ? (
              <div className="mt-1 border-t border-subtle pt-1">
                <ManageGroupsLink data-debug-id="agent-panel-model-manage-groups" className={touch ? 'min-h-11 px-3' : 'px-3'} />
              </div>
            ) : null}
          </div>
          {groupChosen ? props.groupNotice : null}
        </>
      )}
      {groupChosen ? (
        <div className="flex flex-col gap-2" data-debug-id="agent-panel-model-group">
          <Text as="label" role="body-sm" tone="muted" id={`${selectId}-strategy-label`} className="sr-only">
            Strategy for {selectedGroup?.name || 'the provider group'}
          </Text>
          <Select
            aria-labelledby={`${selectId}-strategy-label`}
            data-debug-id="agent-panel-model-group-strategy"
            width="full"
            size={touch ? 'lg' : 'md'}
            mobileSheet={touch}
            className={touch ? '[&>button]:min-h-11' : ''}
            value={props.selectedGroupStrategy || ''}
            disabled={disabled || !props.onSelectGroupStrategy}
            options={providerGroupStrategyOptions(selectedGroup)}
            onChange={(strategy) => props.onSelectGroupStrategy?.(strategy)}
          />
          {props.groupStatus}
        </div>
      ) : null}
      {current ? (
        <div className="flex flex-col gap-1.5">
          <Text as="label" role="body-sm" tone="muted" id={`${selectId}-label`} className="sr-only">
            Model for {providerName} on {bridgeLabel}
          </Text>
          <Select
            aria-labelledby={`${selectId}-label`}
            data-debug-id="agent-panel-model-select"
            width="full"
            size={touch ? 'lg' : 'md'}
            mobileSheet={touch}
            className={touch ? 'font-mono [&>button]:min-h-11' : 'font-mono'}
            value={selectedModel}
            disabled={disabled || modelValues.length === 0}
            placeholder="No models discovered"
            options={modelValues.map((model) => ({ value: model, label: modelOptionLabel(model) }))}
            onChange={(model) => props.onSelectModel(model)}
          />
        </div>
      ) : null}
      {props.refreshError ? (
        <Text role="caption" className="text-danger" data-debug-id="agent-panel-model-refresh-error">{props.refreshError}</Text>
      ) : null}
    </AgentPanelSection>
  );
}

export default ModelSection;
