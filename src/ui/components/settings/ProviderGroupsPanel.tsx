/**
 * Settings › Provider groups (REQ-PG-6): the user's named, ordered lists of models
 * that agents pick from anywhere they pick a model. The Hub launches on the first
 * available model (or takes turns, per the group's "Pick") and moves on when a
 * sign-in or quota runs out.
 *
 * Two views on one route, `#/settings/provider-groups`:
 *  - the list (`?group` absent): one row per group with its pick, model count and
 *    provider badges; an empty state with "New group" when there are none;
 *  - the editor (`?group=<pg_id>` or `?group=new`): Name, Pick, the ordered Models
 *    (drag or arrow keys to reorder, model per row, remove), inline "Paused: quota ·
 *    Retry now" for a model cooling down on the chosen bridge, Add model, Delete group.
 */
import React, { useEffect, useId, useMemo, useState } from 'react';
import { Alert, Button, EmptyState, FormField, Icon, IconButton, Input, Select, Spinner, Text } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import { useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import {
  useClearProviderGroupCooldownsMutation,
  useCreateProviderGroupMutation,
  useDeleteProviderGroupMutation,
  useListProviderGroupsQuery,
  usePreviewProviderGroupQuery,
  useUpdateProviderGroupMutation,
  type ProviderGroup,
  type ProviderGroupEntry,
  type ProviderGroupSkip,
} from '../../api/endpoints/providerGroups';
import { getRouteSearch, navigateTo } from '../../utils/appLocation';
import { radioGroupKeyDown, radioTabStop } from '../agentSettings/radioGroup';
import { providerDisplayName } from '../agentSettings/RuntimeSection';
import { catalogKey, useProviderGroupCatalog, type ProviderGroupCatalogOption } from '../providers/providerGroupCatalog';
import { ProviderBadge, ProviderGroupStack } from '../providers/ProviderStack';
import {
  PROVIDER_GROUP_DRAFT_MESSAGES,
  PROVIDER_GROUP_MAX_ENTRIES,
  PROVIDER_GROUP_STRATEGY_HINTS,
  PROVIDER_GROUP_STRATEGY_LABELS,
  PROVIDER_GROUP_STRATEGY_ORDER,
  PROVIDER_GROUPS_SETTINGS_HREF,
  emptyProviderGroupDraft,
  moveEntry,
  moveEntryTo,
  orderedEntries,
  providerGroupDraftFrom,
  providerGroupDraftProblem,
  providerGroupClearArgs,
  providerGroupClearNote,
  providerGroupEditHref,
  providerGroupEntryKey,
  providerGroupFromSearch,
  providerGroupInput,
  providerGroupPausedText,
  providerGroupSkipText,
  providerGroupSummaryLine,
  renumberEntries,
  type ProviderGroupDraft,
} from '../providers/providerGroupChoice';

export const PROVIDER_GROUPS_HELP = "Pick a group anywhere you pick a model. Agents use the first one that's available.";

const bridgeKey = (bridge: any) => String(bridge?.bridge_id || bridge?.id || '');
const bridgeName = (bridge: any) => String(bridge?.label || bridge?.machine_hostname || bridgeKey(bridge));
const bridgeOnline = (bridge: any) => {
  const status = String(bridge?.status || bridge?.runtime_status || '').toLowerCase();
  return bridge?.runtime_connected === true || status === 'online' || status === 'connected';
};

/** The group the route opens: '' = the list, 'new' = a new group, else a pg id. */
export function useProviderGroupRoute(): string {
  const [route, setRoute] = useState(() => providerGroupFromSearch(getRouteSearch()));
  useEffect(() => {
    const changed = () => setRoute(providerGroupFromSearch(getRouteSearch()));
    window.addEventListener('hashchange', changed);
    return () => window.removeEventListener('hashchange', changed);
  }, []);
  return route;
}

/** "New group" for the Settings header (desktop), shown on the list only. */
export function ProviderGroupsHeaderAction() {
  const route = useProviderGroupRoute();
  if (route) return null;
  return (
    <Button variant="primary" size="sm" data-debug-id="provider-groups-new" onClick={() => navigateTo(providerGroupEditHref('new'))}>
      New group
    </Button>
  );
}

// ------------------------------------------------------------------ list

function GroupRow({ group }: { group: ProviderGroup }) {
  return (
    <li>
      <button
        type="button"
        data-debug-id={`provider-group-row-${group.provider_group_id}`}
        onClick={() => navigateTo(providerGroupEditHref(group.provider_group_id))}
        className="flex min-h-14 w-full min-w-0 items-center gap-3 px-4 py-3 text-left hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus"
      >
        <span className="flex min-w-0 flex-1 flex-col">
          <Text as="span" role="title" className="truncate">{group.name}</Text>
          <Text as="span" role="body-sm" tone="muted" className="truncate">{providerGroupSummaryLine(group)}</Text>
        </span>
        <ProviderGroupStack group={group} size={20} data-debug-id={`provider-group-row-${group.provider_group_id}-providers`} />
        <Icon name="chevron-right" size="sm" className="shrink-0 text-muted" />
      </button>
    </li>
  );
}

function GroupList({ groups }: { groups: ProviderGroup[] }) {
  if (!groups.length) {
    return (
      <div data-debug-id="provider-groups-empty" className="rounded-[var(--radius-lg)] border border-subtle bg-surface-raised">
        <EmptyState
          icon="layers"
          title="No provider groups yet"
          description="Put a few models in a group, then pick the group anywhere you pick a model. Agents use the first one that's available and move on when a sign-in or quota runs out."
          action={<Button variant="primary" data-debug-id="provider-groups-empty-new" leading={<Icon name="plus" size="sm" />} onClick={() => navigateTo(providerGroupEditHref('new'))}>New group</Button>}
        />
      </div>
    );
  }
  return (
    <div className="flex min-w-0 flex-col gap-3">
      <ul data-debug-id="provider-groups-list" className="min-w-0 divide-y divide-[var(--color-border-subtle)] overflow-hidden rounded-[var(--radius-lg)] border border-subtle bg-surface-raised">
        {groups.map((group) => <GroupRow key={group.provider_group_id} group={group} />)}
      </ul>
      <Text role="body-sm" tone="muted" data-debug-id="provider-groups-help">{PROVIDER_GROUPS_HELP}</Text>
    </div>
  );
}

// ------------------------------------------------------------------ editor

function StrategyControl({ value, onChange, disabled }: { value: ProviderGroupDraft['strategy']; onChange: (s: ProviderGroupDraft['strategy']) => void; disabled: boolean }) {
  const labelId = useId();
  const items = PROVIDER_GROUP_STRATEGY_ORDER.map((s) => ({ value: s, disabled }));
  const tabStop = radioTabStop(items, value);
  const select = (next: string) => { if (!disabled) onChange(next as ProviderGroupDraft['strategy']); };
  return (
    <div className="flex min-w-0 flex-col gap-1.5">
      <Text as="span" role="label" tone="muted" id={labelId}>Pick</Text>
      <div
        role="radiogroup"
        aria-labelledby={labelId}
        data-debug-id="provider-group-editor-strategy"
        onKeyDown={radioGroupKeyDown(items, value, select)}
        className="grid w-full grid-cols-2 gap-0.5 rounded-[var(--radius-md)] border border-subtle bg-surface-raised p-0.5 sm:inline-grid sm:w-auto sm:grid-cols-4 sm:self-start"
      >
        {PROVIDER_GROUP_STRATEGY_ORDER.map((strategy) => {
          const checked = strategy === value;
          return (
            <div
              key={strategy}
              role="radio"
              aria-checked={checked}
              aria-disabled={disabled || undefined}
              tabIndex={strategy === tabStop ? 0 : -1}
              data-radio-value={strategy}
              data-debug-id={`provider-group-editor-strategy-${strategy}`}
              onClick={() => select(strategy)}
              onKeyDown={(event) => { if (event.key === ' ' || event.key === 'Enter') { event.preventDefault(); select(strategy); } }}
              className={[
                'flex min-h-8 cursor-pointer items-center justify-center whitespace-nowrap rounded-[var(--radius-sm)] px-3 text-body-sm outline-none focus-visible:shadow-focus',
                checked ? 'bg-neutral-soft font-medium text-primary' : 'text-muted hover:text-primary',
                disabled ? 'cursor-not-allowed opacity-[0.45]' : '',
              ].join(' ')}
            >
              {PROVIDER_GROUP_STRATEGY_LABELS[strategy]}
            </div>
          );
        })}
      </div>
      <Text role="caption" tone="muted">{PROVIDER_GROUP_STRATEGY_HINTS[value]}</Text>
    </div>
  );
}

interface EntryState {
  skip?: ProviderGroupSkip;
}

function EntryRow({ entry, index, count, catalog, state, disabled, retrying, onChange, onMove, onDropFrom, onRemove, onRetry }: {
  entry: ProviderGroupEntry; index: number; count: number; catalog: ProviderGroupCatalogOption[]; state: EntryState;
  disabled: boolean; retrying: boolean;
  onChange: (next: ProviderGroupEntry) => void; onMove: (delta: number) => void; onDropFrom: (from: number) => void;
  onRemove: () => void; onRetry?: () => void;
}) {
  const [dragOver, setDragOver] = useState(false);
  const key = catalogKey(entry.provider, entry.provider_profile);
  const option = catalog.find((o) => o.key === key);
  const name = option?.label || (entry.provider ? providerDisplayName(entry.provider) + (entry.provider_profile && entry.provider_profile !== entry.provider ? ` (${entry.provider_profile})` : '') : '');
  const models = option?.models || [];
  const modelOptions = [
    { value: '', label: 'Default model' },
    ...models.map((m) => ({ value: m, label: m })),
    ...(entry.model && !models.includes(entry.model) ? [{ value: entry.model, label: entry.model }] : []),
  ];
  const paused = providerGroupPausedText(state.skip);
  const otherSkip = state.skip && !paused ? providerGroupSkipText(state.skip) : '';
  return (
    <li
      data-debug-id={`provider-group-editor-entry-${index}`}
      onDragOver={(event) => { if (disabled) return; event.preventDefault(); setDragOver(true); }}
      onDragLeave={() => setDragOver(false)}
      onDrop={(event) => {
        event.preventDefault();
        setDragOver(false);
        const from = Number(event.dataTransfer.getData('text/plain'));
        if (Number.isInteger(from)) onDropFrom(from);
      }}
      className={`grid min-w-0 grid-cols-[auto_auto_minmax(0,1fr)_auto_auto] items-center gap-2 px-2 py-2 sm:gap-3 sm:px-3 ${dragOver ? 'bg-neutral-soft' : ''}`}
    >
      <button
        type="button"
        draggable={!disabled}
        disabled={disabled}
        aria-label={`Reorder ${name || 'model'}: position ${index + 1} of ${count}. Use the up and down arrow keys to move it.`}
        data-debug-id={`provider-group-editor-entry-${index}-handle`}
        onDragStart={(event) => { event.dataTransfer.effectAllowed = 'move'; event.dataTransfer.setData('text/plain', String(index)); }}
        onKeyDown={(event) => {
          if (event.key === 'ArrowUp' && index > 0) { event.preventDefault(); onMove(-1); }
          if (event.key === 'ArrowDown' && index < count - 1) { event.preventDefault(); onMove(1); }
        }}
        className="inline-flex h-8 w-6 cursor-grab items-center justify-center rounded-[var(--radius-sm)] text-faint hover:text-primary focus-visible:outline-none focus-visible:shadow-focus active:cursor-grabbing disabled:cursor-not-allowed"
      >
        <Icon name="grip" size="sm" />
      </button>
      {entry.provider ? <ProviderBadge provider={entry.provider} size={24} /> : <span aria-hidden="true" className="h-6 w-6 rounded-[var(--radius-sm)] border border-dashed border-strong" />}
      <div className="flex min-w-0 flex-col">
        {entry.provider ? (
          <span className="flex min-w-0 items-center gap-2">
            <Text as="span" role="body" className="truncate text-primary">{name}</Text>
            {entry.transport ? <Text as="span" role="caption" tone="muted" className="shrink-0">{entry.transport.toUpperCase()}</Text> : null}
          </span>
        ) : (
          <Select width="full" size="sm" aria-label={`Provider for model ${index + 1}`} data-debug-id={`provider-group-editor-entry-${index}-provider`}
            value="" placeholder="Choose a provider" disabled={disabled}
            options={catalog.map((o) => ({ value: o.key, label: o.label }))}
            onChange={(value) => {
              const next = catalog.find((o) => o.key === value);
              if (next) onChange({ ...entry, provider: next.provider, provider_profile: next.profile, model: '' });
            }} />
        )}
        {paused ? (
          <span className="flex min-w-0 flex-wrap items-center gap-x-1 text-caption text-warning" data-debug-id={`provider-group-editor-entry-${index}-paused`}>
            <span>{paused}</span>
            {onRetry ? <>
              <span aria-hidden="true">·</span>
              <button type="button" data-debug-id={`provider-group-editor-entry-${index}-retry`} disabled={retrying}
                onClick={onRetry} className="rounded-[var(--radius-sm)] font-medium underline-offset-2 hover:underline focus-visible:outline-none focus-visible:shadow-focus disabled:opacity-[0.45]">
                {retrying ? 'Retrying…' : 'Retry now'}
              </button>
            </> : null}
          </span>
        ) : otherSkip ? (
          <Text as="span" role="caption" tone="muted" className="truncate">{otherSkip}</Text>
        ) : null}
      </div>
      <Select size="sm" aria-label={`Model for ${name || `model ${index + 1}`}`} data-debug-id={`provider-group-editor-entry-${index}-model`}
        className="max-w-[8.5rem] font-mono sm:max-w-[12rem]" value={entry.model} disabled={disabled || !entry.provider} options={modelOptions}
        onChange={(model) => onChange({ ...entry, model })} />
      <IconButton icon="close" size="sm" variant="ghost" label={`Remove ${name || `model ${index + 1}`}`} data-debug-id={`provider-group-editor-entry-${index}-remove`}
        disabled={disabled} onClick={onRemove} />
    </li>
  );
}

/**
 * The saved group's per-bridge state, keyed by entry (provider, profile, model,
 * connection) so it still lines up while the draft is reordered.
 */
function useEntryStates(group: ProviderGroup | null, bridgeId: string) {
  const preview = usePreviewProviderGroupQuery(
    { groupId: group?.provider_group_id || '', bridgeId },
    { skip: !group || !bridgeId },
  );
  return useMemo(() => {
    const byKey = new Map<string, EntryState>();
    const data: any = preview.data;
    if (!group || !data) return { byKey, noValidEntry: false, fetching: preview.isFetching };
    for (const skip of (data.skipped || []) as ProviderGroupSkip[]) {
      const entry = orderedEntries(group).find((e) => e.position === skip.position);
      if (entry) byKey.set(providerGroupEntryKey(entry), { skip });
    }
    return { byKey, noValidEntry: Boolean(data.noValidEntry), fetching: preview.isFetching };
  }, [group, preview.data, preview.isFetching]);
}

function GroupEditor({ group, bridges }: { group: ProviderGroup | null; bridges: any[] }) {
  const [draft, setDraft] = useState<ProviderGroupDraft>(() => group ? providerGroupDraftFrom(group) : emptyProviderGroupDraft());
  const [create, createState] = useCreateProviderGroupMutation();
  const [update, updateState] = useUpdateProviderGroupMutation();
  const [remove, removeState] = useDeleteProviderGroupMutation();
  const [clearCooldowns, clearState] = useClearProviderGroupCooldownsMutation();
  const [error, setError] = useState('');
  const [touched, setTouched] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const catalog = useProviderGroupCatalog(bridges, true);
  const defaultBridge = bridges.find(bridgeOnline) || bridges[0];
  const [bridgeId, setBridgeId] = useState(() => bridgeKey(defaultBridge));
  useEffect(() => { if (!bridgeId && defaultBridge) setBridgeId(bridgeKey(defaultBridge)); }, [bridgeId, defaultBridge]);
  const states = useEntryStates(group, bridgeId);

  const saving = createState.isLoading || updateState.isLoading;
  const busy = saving || removeState.isLoading;
  const problem = providerGroupDraftProblem(draft);
  const dirty = !group || JSON.stringify(providerGroupInput(draft)) !== JSON.stringify(providerGroupInput(providerGroupDraftFrom(group)));
  const setEntries = (entries: ProviderGroupEntry[]) => setDraft((d) => ({ ...d, entries: renumberEntries(entries) }));
  const backToList = () => navigateTo(PROVIDER_GROUPS_SETTINGS_HREF);

  async function save() {
    setTouched(true);
    if (problem || saving) return;
    setError('');
    try {
      const input = providerGroupInput(draft);
      if (group) await update({ id: group.provider_group_id, expected_revision: group.revision, ...input }).unwrap();
      else { await create(input).unwrap(); backToList(); }
    } catch (e: any) {
      setError(e?.status === 409 || e?.originalStatus === 409 || e?.code === 'conflict'
        ? 'This group changed somewhere else. Go back and open it again.' : apiErrorText(e, 'Could not save the group.'));
    }
  }

  async function deleteGroup() {
    if (!group) return;
    try {
      await remove({ id: group.provider_group_id, expected_revision: group.revision }).unwrap();
      backToList();
    } catch { /* shown from removeState */ }
  }

  const retryKey = clearState.isLoading ? JSON.stringify(clearState.originalArgs) : '';
  return (
    <div className="flex min-w-0 flex-col gap-5" data-debug-id="provider-group-editor">
      <button type="button" data-debug-id="provider-group-editor-back" onClick={backToList}
        className="inline-flex min-h-8 items-center gap-1 self-start rounded-[var(--radius-md)] pr-2 text-body-sm text-muted hover:text-primary focus-visible:outline-none focus-visible:shadow-focus">
        <Icon name="chevron-left" size="sm" /> Provider groups
      </button>

      <FormField label="Name" error={touched && problem === 'name_required' ? PROVIDER_GROUP_DRAFT_MESSAGES.name_required : undefined}>
        <Input width="full" value={draft.name} maxLength={80} data-debug-id="provider-group-editor-name" disabled={busy}
          onChange={(name) => setDraft((d) => ({ ...d, name }))} placeholder="Fast coding" />
      </FormField>

      <StrategyControl value={draft.strategy} disabled={busy} onChange={(strategy) => setDraft((d) => ({ ...d, strategy }))} />

      <div className="flex min-w-0 flex-col gap-1.5">
        <div className="flex min-w-0 flex-wrap items-center justify-between gap-2">
          <Text as="span" role="label" tone="muted">Models</Text>
          {group && bridges.length ? (
            <span className="flex min-w-0 items-center gap-2">
              {states.fetching || catalog.loading ? <Spinner size="sm" /> : null}
              <Text as="span" role="caption" tone="muted">Status on</Text>
              <Select size="sm" aria-label="Show status on bridge" data-debug-id="provider-group-editor-bridge" value={bridgeId}
                options={bridges.map((b) => ({ value: bridgeKey(b), label: bridgeName(b) + (bridgeOnline(b) ? '' : ' (offline)') }))}
                onChange={setBridgeId} />
            </span>
          ) : catalog.loading ? <Spinner size="sm" /> : null}
        </div>
        {draft.entries.length ? (
          <ol data-debug-id="provider-group-editor-entries" className="min-w-0 divide-y divide-[var(--color-border-subtle)] rounded-[var(--radius-lg)] border border-subtle bg-surface-raised">
            {draft.entries.map((entry, index) => {
              const state = states.byKey.get(providerGroupEntryKey(entry)) || {};
              const clearArgs = providerGroupClearArgs(bridgeId, entry, state.skip);
              return (
                <EntryRow key={`${index}:${entry.provider}:${entry.provider_profile}:${entry.model}`} entry={entry} index={index} count={draft.entries.length}
                  catalog={catalog.options} state={state} disabled={busy}
                  retrying={retryKey === JSON.stringify(clearArgs)}
                  onChange={(next) => setEntries(draft.entries.map((e, i) => i === index ? next : e))}
                  onMove={(delta) => setDraft((d) => ({ ...d, entries: moveEntry(d.entries, index, delta) }))}
                  onDropFrom={(from) => setDraft((d) => ({ ...d, entries: moveEntryTo(d.entries, from, index) }))}
                  onRemove={() => setEntries(draft.entries.filter((_, i) => i !== index))}
                  onRetry={bridgeId ? () => void clearCooldowns(clearArgs) : undefined} />
              );
            })}
          </ol>
        ) : (
          <div className="rounded-[var(--radius-lg)] border border-dashed border-subtle px-4 py-6 text-center">
            <Text role="body-sm" tone="muted">No models yet. Add the models this group may use, in the order to try them.</Text>
          </div>
        )}
        {states.noValidEntry ? (
          <Text role="caption" tone="danger" data-debug-id="provider-group-editor-no-valid-entry">No model in this group can start on this bridge right now.</Text>
        ) : null}
        {clearState.isError ? <Text role="caption" tone="danger">{apiErrorText(clearState.error, 'Could not retry this model.')}</Text> : null}
        {clearState.isSuccess && providerGroupClearNote(clearState.data?.cleared) ? (
          <Text role="caption" tone="muted" data-debug-id="provider-group-editor-clear-note">{providerGroupClearNote(clearState.data?.cleared)}</Text>
        ) : null}
      </div>

      <div className="flex min-w-0 flex-wrap items-center justify-between gap-2">
        <Button variant="secondary" size="sm" data-debug-id="provider-group-editor-add-entry" leading={<Icon name="plus" size="sm" />}
          disabled={busy || draft.entries.length >= PROVIDER_GROUP_MAX_ENTRIES}
          onClick={() => setEntries([...draft.entries, { position: draft.entries.length, provider: '', provider_profile: '', model: '', transport: '' }])}>
          Add model
        </Button>
        {group && !confirmDelete ? (
          <button type="button" data-debug-id="provider-group-editor-delete" disabled={busy} onClick={() => setConfirmDelete(true)}
            className="inline-flex min-h-8 items-center rounded-[var(--radius-md)] px-2.5 text-body-sm text-danger hover:bg-danger-soft focus-visible:outline-none focus-visible:shadow-focus disabled:opacity-[0.45]">
            Delete group
          </button>
        ) : null}
      </div>

      {group && confirmDelete ? (
        <div data-debug-id="provider-group-editor-delete-confirm" className="flex min-w-0 flex-col gap-3 rounded-[var(--radius-lg)] border border-danger-soft bg-danger-soft p-4">
          <Text role="body-sm" className="text-primary">Delete {group.name}? Agents using it keep running, but nothing new can start from it.</Text>
          <div className="flex flex-wrap justify-end gap-2">
            <Button variant="secondary" size="sm" disabled={removeState.isLoading} onClick={() => setConfirmDelete(false)}>Keep group</Button>
            <Button variant="danger" size="sm" loading={removeState.isLoading} data-debug-id="provider-group-editor-delete-confirm-button" onClick={() => void deleteGroup()}>Delete group</Button>
          </div>
          {removeState.isError ? <Alert tone="danger">{apiErrorText(removeState.error, 'Could not delete the group.')}</Alert> : null}
        </div>
      ) : null}

      {touched && problem && problem !== 'name_required' ? <Alert tone="danger">{PROVIDER_GROUP_DRAFT_MESSAGES[problem]}</Alert> : null}
      {error ? <div data-debug-id="provider-group-editor-error"><Alert tone="danger">{error}</Alert></div> : null}
      {dirty ? (
        <div data-debug-id="provider-group-editor-save-bar" className="flex flex-wrap justify-end gap-2 border-t border-subtle pt-4">
          <Button variant="secondary" data-debug-id="provider-group-editor-cancel" disabled={saving} onClick={() => group ? setDraft(providerGroupDraftFrom(group)) : backToList()}>
            {group ? 'Discard changes' : 'Cancel'}
          </Button>
          <Button variant="primary" data-debug-id="provider-group-editor-save" loading={saving} onClick={() => void save()}>
            {group ? 'Save group' : 'Create group'}
          </Button>
        </div>
      ) : null}
    </div>
  );
}

// ------------------------------------------------------------------ panel

export default function ProviderGroupsPanel() {
  const route = useProviderGroupRoute();
  const groupsQuery = useListProviderGroupsQuery();
  const bridgesQuery = useListBridgesQuery(undefined);
  const bridges = useMemo(() => (bridgesQuery.data?.bridges || [])
    .filter((b: any) => String(b?.status || b?.runtime_status || '').toLowerCase() !== 'revoked'), [bridgesQuery.data]);
  const groups = groupsQuery.data || [];
  const editing = route && route !== 'new' ? groups.find((g) => g.provider_group_id === route) || null : null;

  let body: React.ReactNode;
  if (groupsQuery.isLoading) body = <div className="flex justify-center py-8"><Spinner /></div>;
  else if (groupsQuery.isError) {
    body = (
      <Alert tone="danger">
        {apiErrorText(groupsQuery.error, 'Could not load provider groups.')}
        <Button variant="secondary" size="sm" className="ml-2" onClick={() => void groupsQuery.refetch()}>Try again</Button>
      </Alert>
    );
  } else if (route === 'new') body = <GroupEditor key="new" group={null} bridges={bridges} />;
  else if (route && editing) body = <GroupEditor key={editing.provider_group_id + ':' + editing.revision} group={editing} bridges={bridges} />;
  else if (route) {
    body = (
      <div className="flex flex-col gap-3" data-debug-id="provider-group-missing">
        <Text role="body-sm" tone="muted">This group no longer exists.</Text>
        <Button variant="secondary" size="sm" className="self-start" onClick={() => navigateTo(PROVIDER_GROUPS_SETTINGS_HREF)}>Back to provider groups</Button>
      </div>
    );
  } else body = <GroupList groups={groups} />;

  return (
    <div data-debug-id="settings-provider-groups-panel" className="flex min-w-0 flex-col gap-4">
      {/* Phones have no header action slot: the list carries its own "New group". */}
      {!route && groups.length > 0 ? (
        <Button variant="primary" size="sm" className="self-end md:hidden" data-debug-id="provider-groups-new-mobile" leading={<Icon name="plus" size="sm" />}
          onClick={() => navigateTo(providerGroupEditHref('new'))}>New group</Button>
      ) : null}
      {body}
    </div>
  );
}
