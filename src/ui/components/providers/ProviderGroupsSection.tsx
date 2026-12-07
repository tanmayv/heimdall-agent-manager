/**
 * ProviderGroupsSection — the Providers page's advanced, opt-in Provider Groups
 * manager (REQ-PG-6). Collapsed by default: people who only pick a provider and a
 * model never need it.
 *
 * A group is a named, ordered list of entries (provider, profile, model, optional
 * connection) plus a strategy. Agents, chains, Fleet, Actions and Bots can then pick
 * the group in their Provider selector, and the Hub chooses an entry at launch and
 * fails over to the next valid one on sign-in or quota problems. Each saved group
 * can be checked against any bridge (the launch's own selection, without launching).
 */
import { useEffect, useMemo, useState } from 'react';
import { Alert, Badge, Button, FormField, Icon, IconButton, Input, Panel, Select, Spinner, Text } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import {
  PROVIDER_GROUP_STRATEGIES,
  useCreateProviderGroupMutation,
  useDeleteProviderGroupMutation,
  useListProviderGroupsQuery,
  useUpdateProviderGroupMutation,
  type ProviderGroup,
  type ProviderGroupEntry,
} from '../../api/endpoints/providerGroups';
import { providerSetupApi } from './providerSetupApi';
import { ProviderGroupStatus } from './ProviderGroupStatus';
import {
  PROVIDER_GROUP_DRAFT_MESSAGES,
  PROVIDER_GROUP_MAX_ENTRIES,
  PROVIDER_GROUP_STRATEGY_HINTS,
  PROVIDER_GROUP_STRATEGY_LABELS,
  emptyProviderGroupDraft,
  moveEntry,
  orderedEntries,
  providerGroupDraftFrom,
  providerGroupDraftProblem,
  providerGroupEntryLabel,
  providerGroupInput,
  providerGroupSummaryLine,
  renumberEntries,
  type ProviderGroupDraft,
} from './providerGroupChoice';

const bridgeKey = (bridge: any) => String(bridge?.bridge_id || bridge?.id || '');
const bridgeName = (bridge: any) => String(bridge?.label || bridge?.machine_hostname || bridgeKey(bridge));

/** One provider profile seen on any bridge, with the models any bridge reported for it. */
export interface ProviderGroupCatalogOption {
  /** `<provider>` or `<provider>\u0000<profile>` (the Select value). */
  key: string;
  provider: string;
  /** '' for the provider's default profile. */
  profile: string;
  label: string;
  models: string[];
}

export function catalogKey(provider: string, profile: string): string {
  return profile && profile !== provider ? `${provider}\u0000${profile}` : provider;
}

/** Merges the bridges' provider status rows into one choice list (retired rows left out). */
export function providerGroupCatalog(rowsPerBridge: any[][]): ProviderGroupCatalogOption[] {
  const out = new Map<string, ProviderGroupCatalogOption>();
  for (const rows of rowsPerBridge) {
    for (const row of rows || []) {
      if (!row?.provider || (row.catalog_state && row.catalog_state !== 'active')) continue;
      const provider = String(row.provider);
      const profileId = String(row.profile_id || provider);
      const profile = profileId === provider ? '' : profileId;
      const key = catalogKey(provider, profile);
      const name = String(row.display_name || provider);
      const option = out.get(key) || {
        key, provider, profile,
        label: profile ? `${name} (${profile.startsWith(provider + '-') ? profile.slice(provider.length + 1) : profile})` : name,
        models: [],
      };
      for (const m of Array.isArray(row.models) ? row.models : []) {
        const id = String(m?.model_id || '');
        if (id && (!m?.state || m.state === 'active') && !option.models.includes(id)) option.models.push(id);
      }
      out.set(key, option);
    }
  }
  return [...out.values()].sort((a, b) => a.label.localeCompare(b.label));
}

function useProviderGroupCatalog(bridges: any[], enabled: boolean) {
  const ids = bridges.map(bridgeKey).filter(Boolean).join(',');
  const [state, setState] = useState<{ options: ProviderGroupCatalogOption[]; loading: boolean }>({ options: [], loading: false });
  useEffect(() => {
    if (!enabled || !ids) return;
    let cancelled = false;
    setState((s) => ({ ...s, loading: true }));
    void Promise.all(ids.split(',').map((id) => providerSetupApi.get(id, true).then((r) => r.providers as any[]).catch(() => [])))
      .then((rows) => { if (!cancelled) setState({ options: providerGroupCatalog(rows), loading: false }); });
    return () => { cancelled = true; };
  }, [ids, enabled]);
  return state;
}

const TRANSPORT_OPTIONS = [
  { value: '', label: 'Default connection' },
  { value: 'acp', label: 'ACP' },
  { value: 'pty', label: 'PTY' },
];

function EntryEditor({ entry, index, count, catalog, onChange, onMove, onRemove, disabled }: {
  entry: ProviderGroupEntry; index: number; count: number; catalog: ProviderGroupCatalogOption[];
  onChange: (next: ProviderGroupEntry) => void; onMove: (delta: number) => void; onRemove: () => void; disabled: boolean;
}) {
  const key = catalogKey(entry.provider, entry.provider_profile);
  const option = catalog.find((o) => o.key === key);
  const providerOptions = [
    ...catalog.map((o) => ({ value: o.key, label: o.label })),
    ...(entry.provider && !option ? [{ value: key, label: providerGroupEntryLabel({ ...entry, model: '', transport: '' }).replace(/ · default model$/, '') }] : []),
  ];
  const models = option?.models || [];
  const modelOptions = [
    { value: '', label: 'Provider default model' },
    ...models.map((m) => ({ value: m, label: m })),
    ...(entry.model && !models.includes(entry.model) ? [{ value: entry.model, label: entry.model }] : []),
  ];
  return (
    <li data-debug-id={`provider-group-editor-entry-${index}`} className="grid min-w-0 grid-cols-1 gap-2 border-b border-subtle py-3 last:border-b-0 sm:grid-cols-[1.5rem_minmax(0,1fr)_minmax(0,1fr)_minmax(0,11rem)_auto] sm:items-end">
      <Text as="span" role="caption" tone="muted" className="whitespace-nowrap tabular-nums sm:pb-2.5 sm:text-right"><span className="sm:sr-only">Entry </span>{index + 1}</Text>
      <FormField label="Provider">
        <Select width="full" aria-label={`Provider for entry ${index + 1}`} data-debug-id={`provider-group-editor-entry-${index}-provider`}
          value={entry.provider ? key : ''} placeholder="Choose a provider" disabled={disabled} options={providerOptions}
          onChange={(value) => {
            const next = catalog.find((o) => o.key === value);
            if (next) onChange({ ...entry, provider: next.provider, provider_profile: next.profile, model: '' });
          }} />
      </FormField>
      <FormField label="Model">
        <Select width="full" aria-label={`Model for entry ${index + 1}`} data-debug-id={`provider-group-editor-entry-${index}-model`} className="font-mono"
          value={entry.model} disabled={disabled || !entry.provider} options={modelOptions}
          onChange={(model) => onChange({ ...entry, model })} />
      </FormField>
      <FormField label="Connection">
        <Select width="full" aria-label={`Connection for entry ${index + 1}`} data-debug-id={`provider-group-editor-entry-${index}-transport`}
          value={entry.transport} disabled={disabled} options={TRANSPORT_OPTIONS}
          onChange={(transport) => onChange({ ...entry, transport: transport as ProviderGroupEntry['transport'] })} />
      </FormField>
      <div className="flex items-center gap-1">
        <IconButton icon="arrow-up" label={`Move entry ${index + 1} up`} data-debug-id={`provider-group-editor-entry-${index}-up`}
          disabled={disabled || index === 0} onClick={() => onMove(-1)} />
        <IconButton icon="arrow-down" label={`Move entry ${index + 1} down`} data-debug-id={`provider-group-editor-entry-${index}-down`}
          disabled={disabled || index === count - 1} onClick={() => onMove(1)} />
        <IconButton icon="trash" label={`Remove entry ${index + 1}`} data-debug-id={`provider-group-editor-entry-${index}-remove`}
          disabled={disabled} onClick={onRemove} />
      </div>
    </li>
  );
}

function GroupEditor({ group, catalog, catalogLoading, onDone }: {
  group: ProviderGroup | null; catalog: ProviderGroupCatalogOption[]; catalogLoading: boolean; onDone: () => void;
}) {
  const [draft, setDraft] = useState<ProviderGroupDraft>(() => group ? providerGroupDraftFrom(group) : emptyProviderGroupDraft());
  const [create, createState] = useCreateProviderGroupMutation();
  const [update, updateState] = useUpdateProviderGroupMutation();
  const [error, setError] = useState('');
  const [touched, setTouched] = useState(false);
  const saving = createState.isLoading || updateState.isLoading;
  const problem = providerGroupDraftProblem(draft);
  const setEntries = (entries: ProviderGroupEntry[]) => setDraft((d) => ({ ...d, entries: renumberEntries(entries) }));
  async function save() {
    setTouched(true);
    if (problem || saving) return;
    setError('');
    try {
      const input = providerGroupInput(draft);
      if (group) await update({ id: group.provider_group_id, expected_revision: group.revision, ...input }).unwrap();
      else await create(input).unwrap();
      onDone();
    } catch (e: any) {
      setError(e?.status === 409 || e?.originalStatus === 409 || e?.code === 'conflict'
        ? 'This group changed elsewhere. Close the editor and open it again.' : apiErrorText(e, 'Could not save the group.'));
    }
  }
  return (
    <Panel className="min-w-0 space-y-4" data-debug-id="provider-group-editor">
      <Text as="h3" role="title">{group ? `Edit ${group.name}` : 'New provider group'}</Text>
      <div className="grid min-w-0 grid-cols-1 gap-3 sm:grid-cols-2">
        <FormField label="Name" error={touched && problem === 'name_required' ? PROVIDER_GROUP_DRAFT_MESSAGES.name_required : undefined}>
          <Input width="full" value={draft.name} maxLength={80} data-debug-id="provider-group-editor-name" disabled={saving}
            onChange={(name) => setDraft((d) => ({ ...d, name }))} placeholder="Everyday coding" />
        </FormField>
        <FormField label="Strategy" hint={PROVIDER_GROUP_STRATEGY_HINTS[draft.strategy]}>
          <Select width="full" data-debug-id="provider-group-editor-strategy" value={draft.strategy} disabled={saving}
            options={PROVIDER_GROUP_STRATEGIES.map((s) => ({ value: s, label: PROVIDER_GROUP_STRATEGY_LABELS[s] }))}
            onChange={(strategy) => setDraft((d) => ({ ...d, strategy: strategy as ProviderGroupDraft['strategy'] }))} />
        </FormField>
        <FormField label="Description" className="sm:col-span-2">
          <Input width="full" value={draft.description} maxLength={200} data-debug-id="provider-group-editor-description" disabled={saving}
            onChange={(description) => setDraft((d) => ({ ...d, description }))} placeholder="Optional" />
        </FormField>
      </div>
      <div className="min-w-0 space-y-1">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <Text role="body-sm" className="text-primary">Entries, in the order the group tries them</Text>
          {catalogLoading ? <span className="inline-flex items-center gap-2"><Spinner size="sm" /><Text as="span" role="caption" tone="muted">Loading providers</Text></span> : null}
        </div>
        {draft.entries.length ? (
          <ol className="min-w-0">
            {draft.entries.map((entry, index) => (
              <EntryEditor key={index} entry={entry} index={index} count={draft.entries.length} catalog={catalog} disabled={saving}
                onChange={(next) => setEntries(draft.entries.map((e, i) => i === index ? next : e))}
                onMove={(delta) => setDraft((d) => ({ ...d, entries: moveEntry(d.entries, index, delta) }))}
                onRemove={() => setEntries(draft.entries.filter((_, i) => i !== index))} />
            ))}
          </ol>
        ) : (
          <Text role="body-sm" tone="muted">No entries yet. Add the providers and models this group may use.</Text>
        )}
        <Button variant="secondary" size="sm" data-debug-id="provider-group-editor-add-entry" leading={<Icon name="plus" size="sm" />}
          disabled={saving || draft.entries.length >= PROVIDER_GROUP_MAX_ENTRIES}
          onClick={() => setEntries([...draft.entries, { position: draft.entries.length, provider: '', provider_profile: '', model: '', transport: '' }])}>
          Add entry
        </Button>
      </div>
      {touched && problem && problem !== 'name_required' ? <Alert tone="danger">{PROVIDER_GROUP_DRAFT_MESSAGES[problem]}</Alert> : null}
      {error ? <div data-debug-id="provider-group-editor-error"><Alert tone="danger">{error}</Alert></div> : null}
      <div className="flex flex-wrap justify-end gap-2">
        <Button variant="secondary" data-debug-id="provider-group-editor-cancel" disabled={saving} onClick={onDone}>Cancel</Button>
        <Button variant="primary" data-debug-id="provider-group-editor-save" loading={saving} onClick={() => void save()}>
          {group ? 'Save group' : 'Create group'}
        </Button>
      </div>
    </Panel>
  );
}

function GroupCard({ group, bridges, onEdit }: { group: ProviderGroup; bridges: any[]; onEdit: () => void }) {
  const [checkBridge, setCheckBridge] = useState('');
  const [confirming, setConfirming] = useState(false);
  const [remove, removeState] = useDeleteProviderGroupMutation();
  const bridge = bridges.find((b) => bridgeKey(b) === checkBridge);
  return (
    <Panel className="min-w-0 space-y-3" data-debug-id={`provider-group-${group.provider_group_id}`}>
      <div className="flex min-w-0 flex-wrap items-start justify-between gap-2">
        <div className="min-w-0 break-words">
          <div className="flex flex-wrap items-center gap-2">
            <Icon name="layers" size="sm" className="text-muted" />
            <Text as="h3" role="title">{group.name}</Text>
            <Badge>{providerGroupSummaryLine(group)}</Badge>
          </div>
          {group.description ? <Text role="body-sm" tone="muted">{group.description}</Text> : null}
        </div>
        <div className="flex flex-wrap gap-2">
          <Button variant="secondary" size="sm" data-debug-id={`provider-group-${group.provider_group_id}-edit`} leading={<Icon name="pencil" size="sm" />} onClick={onEdit}>Edit</Button>
          {confirming ? (
            <>
              <Button variant="secondary" size="sm" data-debug-id={`provider-group-${group.provider_group_id}-delete-cancel`} onClick={() => setConfirming(false)}>Keep</Button>
              <Button variant="danger" size="sm" loading={removeState.isLoading} data-debug-id={`provider-group-${group.provider_group_id}-delete-confirm`}
                onClick={() => void remove({ id: group.provider_group_id, expected_revision: group.revision }).unwrap().catch(() => undefined)}>
                Delete group
              </Button>
            </>
          ) : (
            <Button variant="ghost" size="sm" data-debug-id={`provider-group-${group.provider_group_id}-delete`} leading={<Icon name="trash" size="sm" />} onClick={() => setConfirming(true)}>Delete</Button>
          )}
        </div>
      </div>
      {confirming ? <Text role="caption" tone="muted">Agents and placements using this group keep running; they can no longer launch from it.</Text> : null}
      {removeState.isError ? <Alert tone="danger">{apiErrorText(removeState.error, 'Could not delete the group.')}</Alert> : null}
      <div className="flex min-w-0 flex-col gap-2 border-t border-subtle pt-3">
        <FormField label="Check on a bridge" hint="Runs the launch's own choice on that bridge, without starting anything.">
          <Select width="full" data-debug-id={`provider-group-${group.provider_group_id}-check-bridge`} value={checkBridge} placeholder="Choose a bridge"
            options={[{ value: '', label: 'Choose a bridge' }, ...bridges.map((b) => ({ value: bridgeKey(b), label: bridgeName(b) + (b.status === 'online' ? '' : ' · offline') }))]}
            onChange={setCheckBridge} />
        </FormField>
        {checkBridge ? (
          <ProviderGroupStatus group={group} bridgeId={checkBridge} bridgeLabel={bridge ? bridgeName(bridge) : checkBridge} showName={false}
            data-debug-id={`provider-group-${group.provider_group_id}-preview`} />
        ) : (
          <ol className="flex min-w-0 flex-col gap-0.5" aria-label={`${group.name} entries`}>
            {orderedEntries(group).map((entry) => (
              <li key={entry.position} className="flex min-w-0 items-center gap-2 px-2 py-1">
                <Text as="span" role="caption" tone="muted" className="w-5 shrink-0 text-right tabular-nums">{entry.position + 1}</Text>
                <Text as="span" role="body-sm" className="min-w-0 break-words text-primary">{providerGroupEntryLabel(entry)}</Text>
              </li>
            ))}
          </ol>
        )}
      </div>
    </Panel>
  );
}

export function ProviderGroupsSection({ bridges }: { bridges: any[] }) {
  const [open, setOpen] = useState(false);
  const groupsQuery = useListProviderGroupsQuery(undefined, { skip: !open });
  // null: no editor; 'new': a new group; otherwise the group id being edited.
  const [editing, setEditing] = useState<string | null>(null);
  const catalog = useProviderGroupCatalog(bridges, open && editing !== null);
  const groups = groupsQuery.data || [];
  const editingGroup = useMemo(() => groups.find((g) => g.provider_group_id === editing) || null, [groups, editing]);
  return (
    <section className="min-w-0 space-y-3" data-debug-id="provider-groups-section">
      <button type="button" aria-expanded={open} data-debug-id="provider-groups-toggle" onClick={() => setOpen((v) => !v)}
        className="flex w-full min-w-0 items-center gap-2 rounded-[var(--radius-md)] py-1 text-left focus-visible:outline-none focus-visible:shadow-focus">
        <Icon name={open ? 'chevron-down' : 'chevron-right'} size="sm" className="shrink-0 text-muted" />
        <Text as="h2" role="heading" className="min-w-0 flex-1">Provider groups</Text>
        <Badge>Advanced</Badge>
      </button>
      <Text role="body-sm" tone="muted">
        Optional. Group several providers and models so an agent can share work between them and move to the next one when a sign-in or quota runs out. Picking a single provider and model keeps working as before.
      </Text>
      {open ? (
        <div className="min-w-0 space-y-3">
          {groupsQuery.isLoading ? <div className="flex justify-center py-4"><Spinner /></div> : null}
          {groupsQuery.isError ? (
            <Alert tone="danger">
              {apiErrorText(groupsQuery.error, 'Could not load provider groups.')}
              <Button variant="secondary" size="sm" className="ml-2" onClick={() => void groupsQuery.refetch()}>Try again</Button>
            </Alert>
          ) : null}
          {editing === 'new' ? <GroupEditor group={null} catalog={catalog.options} catalogLoading={catalog.loading} onDone={() => setEditing(null)} /> : null}
          {groups.map((group) => group.provider_group_id === editing && editingGroup
            ? <GroupEditor key={group.provider_group_id + ':' + group.revision} group={editingGroup} catalog={catalog.options} catalogLoading={catalog.loading} onDone={() => setEditing(null)} />
            : <GroupCard key={group.provider_group_id} group={group} bridges={bridges} onEdit={() => setEditing(group.provider_group_id)} />)}
          {groupsQuery.data && !groups.length && editing !== 'new' ? (
            <Panel><Text role="body-sm" tone="muted">No provider groups yet.</Text></Panel>
          ) : null}
          {editing !== 'new' ? (
            <Button variant="secondary" data-debug-id="provider-groups-new" leading={<Icon name="plus" size="sm" />}
              disabled={!groupsQuery.data} onClick={() => setEditing('new')}>
              New provider group
            </Button>
          ) : null}
        </div>
      ) : null}
    </section>
  );
}

export default ProviderGroupsSection;
