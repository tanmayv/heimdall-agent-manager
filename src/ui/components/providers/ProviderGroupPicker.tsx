/**
 * ProviderGroupPicker — the pieces every model picker shares for Provider Groups
 * (REQ-PG-6): the GROUPS rows (overlapping provider badges + name) listed above the
 * PROVIDERS rows, and the "Manage groups" footer link to Settings › Provider groups.
 * The individual provider + model choice beside them is unchanged.
 */
import type { SelectOption } from '@ui';
import { Icon } from '@ui';
import type { ProviderGroup } from '../../api/endpoints/providerGroups';
import { navigateTo } from '../../utils/appLocation';
import { ProviderGroupStack } from './ProviderStack';
import {
  PROVIDER_GROUPS_HEADING,
  PROVIDER_GROUPS_SETTINGS_HREF,
  PROVIDERS_HEADING,
  providerGroupById,
  providerGroupValue,
} from './providerGroupChoice';

/** Opens Settings › Provider groups. */
export function openProviderGroupSettings() {
  navigateTo(PROVIDER_GROUPS_SETTINGS_HREF);
}

/** The "Manage groups" link under a picker's rows. */
export function ManageGroupsLink({ className = '', onNavigate, 'data-debug-id': debugId }: {
  className?: string;
  /** Runs before navigating (e.g. to close a menu). */
  onNavigate?: () => void;
  'data-debug-id'?: string;
}) {
  return (
    <a
      href={PROVIDER_GROUPS_SETTINGS_HREF}
      data-debug-id={debugId}
      onClick={(event) => { event.preventDefault(); onNavigate?.(); openProviderGroupSettings(); }}
      className={`flex min-h-8 items-center gap-2 rounded-[var(--radius-md)] px-2 text-body-sm text-accent hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus ${className}`}
    >
      <Icon name="layers" size="sm" />
      Manage groups
    </a>
  );
}

/** A group row's label: its providers' badges, then its name. */
export function ProviderGroupOptionLabel({ group, name }: { group?: ProviderGroup; name: string }) {
  return (
    <span className="inline-flex min-w-0 items-center gap-2">
      {group ? <ProviderGroupStack group={group} size={16} /> : <Icon name="layers" size="sm" className="text-muted" />}
      <span className="min-w-0 truncate">{name}</span>
    </span>
  );
}

/**
 * Select options for the GROUPS section: one row per group, plus the selected group
 * when the list no longer holds it (deleted, or still loading).
 */
export function providerGroupPickerOptions(groups: ProviderGroup[] | undefined, selectedGroupId = '', options: { disabled?: boolean } = {}): SelectOption[] {
  const rows: SelectOption[] = (groups || []).map((group) => ({
    value: providerGroupValue(group.provider_group_id),
    label: <ProviderGroupOptionLabel group={group} name={group.name} />,
    text: group.name,
    group: PROVIDER_GROUPS_HEADING,
    disabled: options.disabled,
  }));
  if (selectedGroupId && !providerGroupById(groups, selectedGroupId)) {
    rows.push({ value: providerGroupValue(selectedGroupId), label: `${selectedGroupId} (unavailable)`, text: selectedGroupId, group: PROVIDER_GROUPS_HEADING, disabled: true });
  }
  return rows;
}

/**
 * The full option list: GROUPS first (when there are any), then the individual
 * provider rows under PROVIDERS. Without groups the provider rows stay unheaded,
 * so a picker looks exactly as it did before groups existed.
 */
export function withProviderGroupOptions(providerOptions: SelectOption[], groups: ProviderGroup[] | undefined, selectedGroupId = '', options: { disabled?: boolean } = {}): SelectOption[] {
  const groupRows = providerGroupPickerOptions(groups, selectedGroupId, options);
  if (!groupRows.length) return providerOptions;
  return [...groupRows, ...providerOptions.map((option) => ({ ...option, group: option.group || PROVIDERS_HEADING }))];
}
