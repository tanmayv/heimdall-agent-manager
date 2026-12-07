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
/** Picker section headings: groups come first, then the individual providers. */
export const PROVIDER_GROUPS_HEADING = 'Groups';
export const PROVIDERS_HEADING = 'Providers';
/** Settings › Provider groups (the "Manage groups" link in every picker). */
export const PROVIDER_GROUPS_SETTINGS_PATH = '/settings/provider-groups';
export const PROVIDER_GROUPS_SETTINGS_HREF = '#' + PROVIDER_GROUPS_SETTINGS_PATH;
/** The drill-in editor of one group ('new' for a new one). */
export function providerGroupEditHref(groupId: string): string {
  return PROVIDER_GROUPS_SETTINGS_HREF + '?group=' + encodeURIComponent(groupId);
}
/** The group the Settings route opens ('' = the list, 'new' = a new group). */
export function providerGroupFromSearch(search: string): string {
  return new URLSearchParams(search.startsWith('?') ? search.slice(1) : search).get('group') || '';
}

export function providerGroupValue(groupId: string): string {
  return PROVIDER_GROUP_VALUE_PREFIX + groupId;
}

/** The group id a selector value names ('' for an individual provider or "any"). */
export function providerGroupIdFromValue(value: string | null | undefined): string {
  const text = String(value || '');
  return text.startsWith(PROVIDER_GROUP_VALUE_PREFIX) ? text.slice(PROVIDER_GROUP_VALUE_PREFIX.length) : '';
}

export const PROVIDER_GROUP_STRATEGY_LABELS: Record<ProviderGroupStrategy, string> = {
  round_robin: 'Take turns',
  lru: 'Least recent',
  mru: 'Most recent',
  ordered: 'In order',
};

/** The order the strategies are offered in (the editor's Pick control). */
export const PROVIDER_GROUP_STRATEGY_ORDER: readonly ProviderGroupStrategy[] = ['ordered', 'round_robin', 'lru', 'mru'];

export const PROVIDER_GROUP_STRATEGY_HINTS: Record<ProviderGroupStrategy, string> = {
  round_robin: 'Takes turns through the models.',
  lru: 'Picks the model used longest ago.',
  mru: 'Stays on the model used last while it works.',
  ordered: 'Always starts with the first model; later ones are fallbacks.',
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
    ...PROVIDER_GROUP_STRATEGY_ORDER.map((s) => ({ value: s, label: PROVIDER_GROUP_STRATEGY_LABELS[s] })),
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

/** "In order · 3 models" */
export function providerGroupSummaryLine(group: Pick<ProviderGroup, 'entries' | 'strategy'>, strategyOverride = ''): string {
  const n = group.entries?.length || 0;
  return `${providerGroupStrategyLabel(strategyOverride || group.strategy)} · ${n} ${n === 1 ? 'model' : 'models'}`;
}

/** The group's distinct providers in try order (the overlapping logo badges). */
export function providerGroupProviders(group: Pick<ProviderGroup, 'entries'> | undefined): string[] {
  return Array.from(new Set(orderedEntries(group).map((e) => e.provider).filter(Boolean)));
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

/** Short fault words for the inline "Paused: quota" and "Switched from Codex: quota" notes. */
const SKIP_CAUSE_SHORT: Record<string, string> = {
  auth_required: 'auth',
  quota_exhausted: 'quota',
  rate_limited: 'rate limit',
  model_unavailable: 'model unavailable',
};

/** "quota" / "auth" / "rate limit" for a fault cause ('' when unknown). */
export function providerGroupCauseWord(cause: string | null | undefined): string {
  const key = String(cause || '');
  return SKIP_CAUSE_SHORT[key] || key.replaceAll('_', ' ');
}

/** "Paused: quota" for a cooling-down entry, '' for anything else. */
export function providerGroupPausedText(skip: Pick<ProviderGroupSkip, 'reason' | 'cause'> | undefined): string {
  if (!skip || skip.reason !== 'cooling_down') return '';
  const word = providerGroupCauseWord(skip.cause);
  return word ? `Paused: ${word}` : 'Paused';
}

/**
 * "Switched from Codex: quota" when the instance runs on a later entry because an
 * earlier one faulted (cooling down or already tried by this agent). Names the
 * faulted entry closest before the active one; '' when nothing failed over.
 */
export function providerGroupSwitchNotice(
  group: Pick<ProviderGroup, 'entries'> | undefined,
  skipped: readonly Pick<ProviderGroupSkip, 'position' | 'reason' | 'cause'>[],
  activePosition: number,
  providerLabel: (provider: string) => string = (p) => p,
): string {
  const entries = orderedEntries(group);
  const faulted = skipped.filter(skipIsFailover).filter((s) => activePosition < 0 || s.position !== activePosition);
  if (!faulted.length) return '';
  const before = faulted.filter((s) => activePosition < 0 || s.position < activePosition).sort((a, b) => b.position - a.position);
  // A later model cooling down (e.g. not signed in) is not a switch away from it, unless
  // this agent already tried it ('excluded').
  const skip = before[0] || faulted.find((s) => s.reason === 'excluded');
  if (!skip) return '';
  const entry = entries.find((e) => e.position === skip.position);
  if (!entry) return '';
  const word = providerGroupCauseWord(skip.cause);
  return `Switched from ${providerLabel(entry.provider)}${word ? ': ' + word : ''}`;
}

/** Faults the Hub cools down for one exact (provider, profile, model) entry; the rest are profile-wide. */
const ENTRY_SCOPE_CAUSES = new Set(['rate_limited', 'model_unavailable']);

export interface ProviderGroupClearArgs { bridge_id: string; provider: string; provider_profile?: string; model?: string }

/**
 * The cooldowns/clear body that undoes one paused entry's cooldown. The Hub cools
 * quota and auth faults for the whole provider profile (Profile scope) and rate
 * limits / missing models for the exact entry (Entry scope); a body with `model`
 * clears only the Entry cooldown, so profile-wide pauses are cleared by profile.
 */
export function providerGroupClearArgs(
  bridgeId: string,
  entry: Pick<ProviderGroupEntry, 'provider' | 'provider_profile' | 'model'>,
  skip: Pick<ProviderGroupSkip, 'cause'> | undefined,
): ProviderGroupClearArgs {
  const args: ProviderGroupClearArgs = { bridge_id: bridgeId, provider: entry.provider };
  if (entry.provider_profile) args.provider_profile = entry.provider_profile;
  if (entry.model && ENTRY_SCOPE_CAUSES.has(String(skip?.cause || ''))) args.model = entry.model;
  return args;
}

/** The note after a Retry now that cleared nothing ('' when something was cleared). */
export function providerGroupClearNote(cleared: number | undefined): string {
  return cleared === 0 ? 'Nothing was paused any more; the status will refresh.' : '';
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

/** Moves the entry at `from` to index `to` (drag and drop); the others keep their order. */
export function moveEntryTo(entries: ProviderGroupEntry[], from: number, to: number): ProviderGroupEntry[] {
  if (from === to || from < 0 || to < 0 || from >= entries.length || to >= entries.length) return entries;
  const next = [...entries];
  const [moved] = next.splice(from, 1);
  next.splice(to, 0, moved);
  return renumberEntries(next);
}

/** Identifies an entry across reorders (provider, profile, model, connection). */
export function providerGroupEntryKey(e: Pick<ProviderGroupEntry, 'provider' | 'provider_profile' | 'model' | 'transport'>): string {
  return entryKey(e as ProviderGroupEntry);
}

function entryKey(e: ProviderGroupEntry): string {
  return JSON.stringify([e.provider, e.provider_profile || e.provider, e.model, e.transport]);
}

export type ProviderGroupDraftProblem = 'name_required' | 'no_entries' | 'too_many_entries' | 'entry_missing_provider' | 'entry_duplicate';

export const PROVIDER_GROUP_DRAFT_MESSAGES: Record<ProviderGroupDraftProblem, string> = {
  name_required: 'Give the group a name.',
  no_entries: 'Add at least one model.',
  too_many_entries: `Use at most ${PROVIDER_GROUP_MAX_ENTRIES} models.`,
  entry_missing_provider: 'Choose a provider for every model.',
  entry_duplicate: 'Each model can be in the group only once.',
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
