/**
 * providerGroupChoice — how a Provider Group (REQ-PG-6) sits inside the existing
 * Provider selectors, alongside individual providers. Pure helpers, no React.
 *
 * A selector keeps its plain provider values (driver or profile id) and adds one
 * option per user-created group whose value is `group:<pg_id>`. Provider ids never
 * contain ':' (catalog ids are lowercase words; profiles are `<provider>-<name>`),
 * so the prefix cannot collide. When a group is chosen, the Model selector beside it
 * becomes a Strategy selector: the group decides the provider and model at launch.
 */
import {
  PROVIDER_GROUP_STRATEGIES,
  type ProviderGroup,
  type ProviderGroupEntry,
  type ProviderGroupSkip,
  type ProviderGroupStrategy,
} from '../../api/endpoints/providerGroups';

export const PROVIDER_GROUP_VALUE_PREFIX = 'group:';
/** Select option group heading for the groups (individual providers stay ungrouped). */
export const PROVIDER_GROUPS_HEADING = 'Provider groups';

export function providerGroupValue(groupId: string): string {
  return PROVIDER_GROUP_VALUE_PREFIX + groupId;
}

/** The group id a selector value names ('' for an individual provider or "any"). */
export function providerGroupIdFromValue(value: string | null | undefined): string {
  const text = String(value || '');
  return text.startsWith(PROVIDER_GROUP_VALUE_PREFIX) ? text.slice(PROVIDER_GROUP_VALUE_PREFIX.length) : '';
}

export const PROVIDER_GROUP_STRATEGY_LABELS: Record<ProviderGroupStrategy, string> = {
  round_robin: 'Round robin',
  lru: 'Least recently used',
  mru: 'Most recently used',
  ordered: 'In order',
};

export const PROVIDER_GROUP_STRATEGY_HINTS: Record<ProviderGroupStrategy, string> = {
  round_robin: 'Takes turns through the entries.',
  lru: 'Picks the entry used longest ago.',
  mru: 'Stays on the entry used last while it works.',
  ordered: 'Always starts with the first entry; later ones are fallbacks.',
};

export function providerGroupStrategyLabel(strategy: string | null | undefined): string {
  return PROVIDER_GROUP_STRATEGY_LABELS[strategy as ProviderGroupStrategy] || String(strategy || '');
}

export function isProviderGroupStrategy(value: string): value is ProviderGroupStrategy {
  return (PROVIDER_GROUP_STRATEGIES as readonly string[]).includes(value);
}

/** Options for a selector: one per group, under the "Provider groups" heading. */
export function providerGroupSelectOptions(groups: ProviderGroup[] | undefined, options: { disabled?: boolean } = {}) {
  return (groups || []).map((group) => ({
    value: providerGroupValue(group.provider_group_id),
    label: group.name,
    text: group.name,
    group: PROVIDER_GROUPS_HEADING,
    disabled: options.disabled,
  }));
}

/**
 * Strategy options for a selected group: '' keeps the group's own strategy (named in
 * the label), the others override it for this placement only.
 */
export function providerGroupStrategyOptions(group: ProviderGroup | undefined) {
  const own = group ? providerGroupStrategyLabel(group.strategy) : '';
  return [
    { value: '', label: own ? `Group default (${own})` : 'Group default' },
    ...PROVIDER_GROUP_STRATEGIES.map((s) => ({ value: s, label: PROVIDER_GROUP_STRATEGY_LABELS[s] })),
  ];
}

export function providerGroupById(groups: ProviderGroup[] | undefined, groupId: string): ProviderGroup | undefined {
  return groupId ? (groups || []).find((g) => g.provider_group_id === groupId) : undefined;
}

/** "claude · opus" / "codex · default model" / "claude (work) · sonnet · ACP". */
export function providerGroupEntryLabel(entry: Pick<ProviderGroupEntry, 'provider' | 'provider_profile' | 'model' | 'transport'>, providerLabel?: (provider: string) => string): string {
  const name = providerLabel ? providerLabel(entry.provider) : entry.provider;
  const profile = entry.provider_profile && entry.provider_profile !== entry.provider
    ? ` (${entry.provider_profile.startsWith(entry.provider + '-') ? entry.provider_profile.slice(entry.provider.length + 1) : entry.provider_profile})`
    : '';
  const parts = [name + profile, entry.model || 'default model'];
  if (entry.transport) parts.push(entry.transport.toUpperCase());
  return parts.join(' · ');
}

/** Entries sorted by position (the order the group tries them in). */
export function orderedEntries(group: Pick<ProviderGroup, 'entries'> | undefined): ProviderGroupEntry[] {
  return [...(group?.entries || [])].sort((a, b) => a.position - b.position);
}

/** "3 entries · Round robin" */
export function providerGroupSummaryLine(group: Pick<ProviderGroup, 'entries' | 'strategy'>, strategyOverride = ''): string {
  const n = group.entries?.length || 0;
  return `${n} ${n === 1 ? 'entry' : 'entries'} · ${providerGroupStrategyLabel(strategyOverride || group.strategy)}`;
}

export const PROVIDER_GROUP_SKIP_LABELS: Record<string, string> = {
  excluded: 'Already tried',
  cooling_down: 'Cooling down',
  not_launchable: 'Not available',
  no_model: 'Model not found',
  transport_unavailable: 'Connection unavailable',
  acp_not_ready: 'ACP not ready',
};

const SKIP_CAUSE_LABELS: Record<string, string> = {
  auth_required: 'needs sign-in',
  quota_exhausted: 'out of quota',
  rate_limited: 'rate limited',
  model_unavailable: 'model unavailable',
  provider_not_installed: 'not installed',
  provider_disabled: 'turned off on this bridge',
  bridge_offline: 'bridge offline',
};

/** "Cooling down · out of quota" for one skipped entry. */
export function providerGroupSkipText(skip: Pick<ProviderGroupSkip, 'reason' | 'cause'>): string {
  const reason = PROVIDER_GROUP_SKIP_LABELS[skip.reason] || String(skip.reason || '').replaceAll('_', ' ');
  const causeKey = String(skip.cause || '');
  const cause = SKIP_CAUSE_LABELS[causeKey] || causeKey.replaceAll('_', ' ');
  return cause && cause !== String(skip.reason || '').replaceAll('_', ' ') ? `${reason} · ${cause}` : reason;
}

/** An entry is a fault cooldown (an earlier launch failed over from it). */
export function skipIsFailover(skip: Pick<ProviderGroupSkip, 'reason'>): boolean {
  return skip.reason === 'cooling_down' || skip.reason === 'excluded';
}

/** The entry of a group matching an active (provider, profile, model) choice, if any. */
export function activeEntryPosition(group: Pick<ProviderGroup, 'entries'> | undefined, active: { provider?: string; provider_profile?: string; model?: string }): number {
  const entries = orderedEntries(group);
  const profile = (e: ProviderGroupEntry) => e.provider_profile || e.provider;
  const activeProfile = active.provider_profile || active.provider || '';
  const sameProvider = entries.filter((e) => e.provider === active.provider && profile(e) === activeProfile);
  const exact = sameProvider.find((e) => e.model === (active.model || ''));
  return (exact || sameProvider.find((e) => !e.model) || sameProvider[0])?.position ?? -1;
}

// ---------------------------------------------------------------- group editor draft

export interface ProviderGroupDraft {
  name: string;
  description: string;
  strategy: ProviderGroupStrategy;
  entries: ProviderGroupEntry[];
}

export const PROVIDER_GROUP_MAX_ENTRIES = 32;

export function emptyProviderGroupDraft(): ProviderGroupDraft {
  return { name: '', description: '', strategy: 'ordered', entries: [] };
}

export function providerGroupDraftFrom(group: ProviderGroup): ProviderGroupDraft {
  return { name: group.name, description: group.description || '', strategy: group.strategy, entries: orderedEntries(group) };
}

/** Positions follow list order (0..n-1), which is what the Hub stores. */
export function renumberEntries(entries: ProviderGroupEntry[]): ProviderGroupEntry[] {
  return entries.map((entry, position) => ({ ...entry, position }));
}

export function moveEntry(entries: ProviderGroupEntry[], index: number, delta: number): ProviderGroupEntry[] {
  const to = index + delta;
  if (to < 0 || to >= entries.length) return entries;
  const next = [...entries];
  [next[index], next[to]] = [next[to], next[index]];
  return renumberEntries(next);
}

function entryKey(e: ProviderGroupEntry): string {
  return JSON.stringify([e.provider, e.provider_profile || e.provider, e.model, e.transport]);
}

export type ProviderGroupDraftProblem = 'name_required' | 'no_entries' | 'too_many_entries' | 'entry_missing_provider' | 'entry_duplicate';

export const PROVIDER_GROUP_DRAFT_MESSAGES: Record<ProviderGroupDraftProblem, string> = {
  name_required: 'Give the group a name.',
  no_entries: 'Add at least one entry.',
  too_many_entries: `Use at most ${PROVIDER_GROUP_MAX_ENTRIES} entries.`,
  entry_missing_provider: 'Choose a provider for every entry.',
  entry_duplicate: 'Each entry must be a different provider, profile, model and connection.',
};

/** The first problem that would make the Hub refuse the draft (null: valid). */
export function providerGroupDraftProblem(draft: ProviderGroupDraft): ProviderGroupDraftProblem | null {
  if (!draft.name.trim()) return 'name_required';
  if (!draft.entries.length) return 'no_entries';
  if (draft.entries.length > PROVIDER_GROUP_MAX_ENTRIES) return 'too_many_entries';
  if (draft.entries.some((e) => !e.provider)) return 'entry_missing_provider';
  if (new Set(draft.entries.map(entryKey)).size !== draft.entries.length) return 'entry_duplicate';
  return null;
}

/** The request body for create/update. */
export function providerGroupInput(draft: ProviderGroupDraft) {
  return {
    name: draft.name.trim(),
    description: draft.description.trim(),
    strategy: draft.strategy,
    entries: renumberEntries(draft.entries).map((e) => ({
      position: e.position,
      provider: e.provider,
      provider_profile: e.provider_profile && e.provider_profile !== e.provider ? e.provider_profile : '',
      model: e.model,
      transport: e.transport,
    })),
  };
}
