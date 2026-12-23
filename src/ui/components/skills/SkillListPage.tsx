/**
 * SkillListPage — `/skills` (docs/plans/skills-catalog-and-usage.md §6.2).
 * ------------------------------------------------------------------
 * The collection layout shared with Memory, Apps and Projects. The catalog is small
 * (≤ 500 catalog skills plus built-ins and memory skills) and its text is sealed,
 * so the whole list is loaded once and tabs, filters and search run in the browser
 * over the decrypted rows. All list state lives in the URL and is REPLACED, never
 * pushed.
 *
 * Each card shows its 30-day usage line and, for skills used in that window, a
 * sparkline (ticket T9). The provider filter keeps the skills agents on that
 * provider have loaded, read from the usage API (`group_by=skill&provider=`).
 */
import React from 'react';
import {
  Alert,
  Badge,
  Button,
  CollectionCard,
  CollectionCardFooter,
  CollectionCardTitle,
  CollectionFilterGroup,
  CollectionFilterOption,
  CollectionGrid,
  CollectionPage,
  Combobox,
  EmptyState,
  IconButton,
  ScopeCatalogNote,
  StatusPill,
  Text,
  scopeCatalogEmptyLabel,
  useCollectionView,
  useMemoryScopeCatalog,
} from '@ui';
import { useDecryptedIssues } from '../vault/VaultText';
import { getRouteSearch } from '../../utils/appLocation';
import { apiErrorText } from '../../api/cookieFetch';
import { useGetSkillUsageQuery, useListSkillInstallsQuery, useListSkillsQuery } from '../../api/endpoints/skills';
import type { SkillInstall, SkillSummary } from '../../api/skillCatalog';
import { SkillSparkline } from './SkillUsageChart';
import { dailyUsageSeries, skillUsageLine, slugsWithLoads, usageProviderOptions, usageRange, utcDay } from './skillUsage';
import {
  SKILL_FILTER_SOURCES,
  SKILL_TABS,
  activeSkillFilterCount,
  filterSkills,
  installSummarySentence,
  installsBySlug,
  isMemorySkill,
  navigateTo,
  parseSkillListUrl,
  replaceSkillListSearch,
  scopeNamerFor,
  skillDetailHref,
  skillNewHref,
  skillSourceLabel,
  type ScopeNamer,
  type SkillListUrlState,
  type SkillTab,
} from './skillModel';

/** The line under a card's description that says who gets the skill. */
export function skillReachText(row: SkillSummary, installs: readonly SkillInstall[], nameOf?: ScopeNamer): string {
  if (row.source === 'builtin') return 'Ships with Heimdall. Every agent receives it.';
  if (isMemorySkill(row)) return 'Delivered by its memory’s targeting.';
  if (row.status === 'archived') return 'Archived. No agent receives it.';
  return installSummarySentence(installs, nameOf);
}

export interface SkillCardProps {
  row: SkillSummary;
  installs: readonly SkillInstall[];
  nameOf?: ScopeNamer;
}

export function SkillCard({ row, installs, nameOf }: SkillCardProps) {
  const href = skillDetailHref(row.slug);
  const title = row.title.trim();
  const description = row.description.trim();
  return (
    <CollectionCard href={href} data-debug-id={`skill-row-${row.slug}`} data-skill-row={row.slug}>
      <div className="flex min-w-0 items-center justify-between gap-2">
        <Text role="code" truncate data-debug-id={`skill-row-slug-${row.slug}`}>{row.slug}</Text>
        <span className="flex shrink-0 items-center gap-1.5">
          {row.status === 'archived' ? <StatusPill tone="neutral">Archived</StatusPill> : null}
          <Badge data-debug-id={`skill-row-source-${row.slug}`}>{skillSourceLabel(row.source)}</Badge>
        </span>
      </div>
      <CollectionCardTitle lines={2} data-debug-id={`skill-row-open-${row.slug}`}>
        {title || row.slug}
      </CollectionCardTitle>
      <p
        data-debug-id={`skill-row-description-${row.slug}`}
        className="m-0 overflow-hidden text-body-sm text-muted [display:-webkit-box] [-webkit-box-orient:vertical] [-webkit-line-clamp:3]"
      >
        {description || <span className="italic text-faint">No description</span>}
      </p>
      <div className="flex min-w-0 items-center justify-between gap-2 text-caption text-muted">
        <span className="min-w-0" data-debug-id={`skill-row-usage-${row.slug}`}>{skillUsageLine(row.loads_30d, row.last_used_at)}</span>
        {row.loads_30d > 0 ? <SkillCardSparkline slug={row.slug} loads={row.loads_30d} /> : null}
      </div>
      <CollectionCardFooter className="mt-auto text-caption">
        <span className="min-w-0" data-debug-id={`skill-row-reach-${row.slug}`}>{skillReachText(row, installs, nameOf)}</span>
        {row.revision > 0 ? <span className="shrink-0 whitespace-nowrap">Revision {row.revision}</span> : null}
      </CollectionCardFooter>
    </CollectionCard>
  );
}

/**
 * The 30-day sparkline of one card. Fetched only for skills used in the window, so
 * the number of requests is bounded by the skills actually in use.
 */
function SkillCardSparkline({ slug, loads }: { slug: string; loads: number }) {
  // One range per UTC day keeps the query key (and the RTK cache) stable.
  const today = utcDay(Date.now());
  const range = React.useMemo(() => usageRange(30), [today]);
  const query = useGetSkillUsageQuery({ skill: slug, groupBy: 'day', from: range.from, to: range.to });
  if (!query.data) return null;
  const values = dailyUsageSeries(query.data.rows, range.days).map((day) => day.loads);
  return <SkillSparkline values={values} label={`${slug}: ${loads} loads in the last 30 days, by day`} debugId={`skill-row-sparkline-${slug}`} />;
}

export default function SkillListPage() {
  const catalog = useMemoryScopeCatalog();
  const [view, setView] = useCollectionView('skills');
  const [urlState, setUrlState] = React.useState<SkillListUrlState>(() => parseSkillListUrl(getRouteSearch()));
  const applyUrlState = React.useCallback((next: SkillListUrlState) => {
    setUrlState(next);
    replaceSkillListSearch(next);
  }, []);

  const skillsQuery = useListSkillsQuery();
  const installsQuery = useListSkillInstallsQuery();
  // Sealed title/description decrypt here (and mask while the vault is locked), so
  // search runs over plaintext and no card can paint ciphertext.
  const rows = useDecryptedIssues(skillsQuery.data || EMPTY_ROWS);
  const installs = installsQuery.data || EMPTY_INSTALLS;
  const bySlug = React.useMemo(() => installsBySlug(installs), [installs]);
  // Provider filter (T9): the choices are the providers the usage API knows; the
  // match set is the skills loaded by agents on the chosen provider.
  const providersQuery = useGetSkillUsageQuery({ groupBy: 'provider' });
  const providerOptions = React.useMemo(() => usageProviderOptions(providersQuery.data), [providersQuery.data]);
  // '' (any) first, then every known provider plus the one in the URL.
  const providerChoices = React.useMemo(
    () => ['', ...Array.from(new Set([...providerOptions, ...(urlState.provider ? [urlState.provider] : [])])).sort()],
    [providerOptions, urlState.provider],
  );
  const providerSkillsQuery = useGetSkillUsageQuery({ groupBy: 'skill', provider: urlState.provider }, { skip: !urlState.provider });
  const providerSlugs = React.useMemo(
    () => (providerSkillsQuery.data ? slugsWithLoads(providerSkillsQuery.data) : undefined),
    [providerSkillsQuery.data],
  );
  const visible = React.useMemo(() => filterSkills(rows, installs, urlState, providerSlugs), [rows, installs, urlState, providerSlugs]);
  const nameOf = React.useMemo(() => scopeNamerFor(catalog), [catalog]);

  const filterCount = activeSkillFilterCount(urlState);
  const clearFilters = () => applyUrlState({ ...urlState, source: '', project: '', template: '', agent: '', provider: '' });
  const searching = Boolean(urlState.q.trim());

  const scopeFilters = ([
    { key: 'project', dim: 'projectIds', label: 'Project', noun: 'projects' },
    { key: 'template', dim: 'templateIds', label: 'Role template', noun: 'role templates' },
    { key: 'agent', dim: 'agentIds', label: 'Agent', noun: 'agents' },
  ] as const).map((entry) => (
    <div key={entry.key} className="w-full">
      <Combobox
        options={[{ value: '', title: `Any ${entry.label.toLowerCase()}` }, ...catalog[entry.dim].options]}
        value={urlState[entry.key]}
        onChange={(next) => applyUrlState({ ...urlState, [entry.key]: next })}
        placeholder={`Any ${entry.label.toLowerCase()}`}
        loading={catalog[entry.dim].loading}
        emptyLabel={scopeCatalogEmptyLabel(catalog[entry.dim], entry.noun)}
        size="sm"
        debugId={`skill-filter-${entry.key}`}
        searchPlaceholder={`Search ${entry.noun}…`}
      />
      <ScopeCatalogNote entry={catalog[entry.dim]} noun={entry.noun} debugId={`skill-filter-${entry.key}-state`} />
    </div>
  ));

  const filters = (
    <>
      <CollectionFilterGroup label="Source">
        {(['', ...SKILL_FILTER_SOURCES] as const).map((source) => (
          <CollectionFilterOption
            key={source || 'any'}
            selected={urlState.source === source}
            onSelect={() => applyUrlState({ ...urlState, source })}
            data-debug-id={`skill-filter-source-${source || 'any'}`}
          >
            {source ? skillSourceLabel(source) : 'Any source'}
          </CollectionFilterOption>
        ))}
      </CollectionFilterGroup>
      <CollectionFilterGroup label="Reaches" hint="Skills installed for this target or for all agents. Memory skills follow their memory.">
        <div className="flex w-full flex-col gap-2">{scopeFilters}</div>
      </CollectionFilterGroup>
      <CollectionFilterGroup label="Used on provider" hint="Skills that agents on this provider have loaded.">
        {providersQuery.isError ? (
          <Text as="div" role="caption" tone="muted" data-debug-id="skill-filter-provider-error">Couldn&apos;t load providers.</Text>
        ) : providerOptions.length === 0 && !urlState.provider ? (
          <Text as="div" role="caption" tone="muted" data-debug-id="skill-filter-provider-empty">
            {providersQuery.isLoading ? 'Loading providers…' : 'No usage recorded yet.'}
          </Text>
        ) : (
          providerChoices.map((provider) => (
              <CollectionFilterOption
                key={provider || 'any'}
                selected={urlState.provider === provider}
                onSelect={() => applyUrlState({ ...urlState, provider })}
                data-debug-id={`skill-filter-provider-${provider || 'any'}`}
              >
                {provider || 'Any provider'}
              </CollectionFilterOption>
            ))
        )}
      </CollectionFilterGroup>
    </>
  );

  function emptyState(): React.ReactNode {
    if (searching) {
      return (
        <EmptyState
          data-debug-id="skill-empty-query"
          icon="search"
          title={`No skills match “${urlState.q.trim()}”`}
          description="Search covers names, titles and descriptions. Sealed text is searchable while the vault is unlocked."
          action={<Button variant="secondary" data-debug-id="skill-empty-clear-search" onClick={() => applyUrlState({ ...urlState, q: '' })}>Clear search</Button>}
        />
      );
    }
    if (filterCount > 0) {
      return (
        <EmptyState
          data-debug-id="skill-empty-filters"
          icon="layers"
          title="No skills match these filters"
          action={<Button variant="secondary" data-debug-id="skill-empty-clear-filters" onClick={clearFilters}>Clear filters</Button>}
        />
      );
    }
    if (urlState.tab === 'archived') {
      return <EmptyState data-debug-id="skill-empty-archived" icon="folder" title="Nothing archived" description="Archiving a skill takes it away from every agent but keeps its history." />;
    }
    if (urlState.tab === 'installed' || urlState.tab === 'memory') {
      return (
        <EmptyState
          data-debug-id={`skill-empty-${urlState.tab}`}
          icon="zap"
          title={urlState.tab === 'installed' ? 'No added skills are installed' : 'No memory skills'}
          description={urlState.tab === 'installed'
            ? 'Install a skill for all agents, a project, a role template or one agent from its page.'
            : 'Approved memories of type skill appear here. They are managed on the Memory page.'}
        />
      );
    }
    return (
      <EmptyState
        data-debug-id="skill-empty-first-run"
        icon="zap"
        title="No skills added yet"
        description="Built-in skills ship with Heimdall and every agent gets them. Add your own skill, or import a SKILL.md, a folder or a .zip, then choose which agents receive it."
        action={(
          <div className="flex flex-wrap justify-center gap-2">
            <Button variant="primary" data-debug-id="skill-empty-new" onClick={() => navigateTo(skillNewHref())}>New skill</Button>
            <Button variant="secondary" data-debug-id="skill-empty-import" onClick={() => navigateTo(skillNewHref(true))}>Import</Button>
          </div>
        )}
      />
    );
  }

  let body: React.ReactNode;
  if (skillsQuery.isLoading) {
    body = (
      <div role="status" aria-live="polite" aria-busy="true" data-debug-id="skill-list-skeleton">
        <span className="sr-only">Loading skills…</span>
        <CollectionGrid columns="md" view={view}>
          {[0, 1, 2, 3, 4, 5].map((i) => (
            <li key={i} aria-hidden="true" className="ui-collection-card">
              <div className="h-4 w-1/3 animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
              <div className="h-4 w-2/3 animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
              <div className="h-3 w-5/6 animate-pulse rounded-[var(--radius-sm)] bg-neutral-soft" />
            </li>
          ))}
        </CollectionGrid>
      </div>
    );
  } else if (visible.length === 0) {
    body = emptyState();
  } else {
    body = (
      <CollectionGrid columns="md" view={view} label={searching ? 'Skill search results' : 'Skills'} data-debug-id="skill-rows">
        {visible.map((row) => (
          <SkillCard key={row.slug} row={row} installs={bySlug.get(row.slug) || EMPTY_INSTALLS} nameOf={nameOf} />
        ))}
      </CollectionGrid>
    );
  }

  return (
    <div data-debug-id="skill-list-page" className="flex w-full min-w-0 flex-1 flex-col">
      <CollectionPage
        title="Skills"
        debugIdPrefix="skill"
        breadcrumbs={[{ label: 'Skills' }]}
        tabs={SKILL_TABS.map((entry) => ({ value: entry.value, label: entry.label, debugId: `skill-tab-${entry.value}` }))}
        activeTab={urlState.tab}
        onTabChange={(next) => applyUrlState({ ...urlState, tab: next as SkillTab })}
        tabsLabel="Skill source"
        searchQuery={urlState.q}
        onSearchChange={(next) => applyUrlState({ ...urlState, q: next })}
        searchPlaceholder="Search names, titles and descriptions…"
        searchDebugId="skill-search-input"
        filters={filters}
        activeFilterCount={filterCount}
        onClearFilters={clearFilters}
        view={view}
        onViewChange={setView}
        extraActions={(
          <IconButton icon="download" label="Import" variant="ghost" size="sm" data-debug-id="skill-import-btn" onClick={() => navigateTo(skillNewHref(true))} />
        )}
        addLabel="New skill"
        onAdd={() => navigateTo(skillNewHref())}
        error={skillsQuery.isError ? (
          <Alert tone="danger" title="Couldn't load skills" data-debug-id="skill-list-error">
            <div className="flex flex-col items-start gap-3">
              <span>{apiErrorText(skillsQuery.error, 'Something went wrong')}</span>
              <Button size="sm" variant="secondary" data-debug-id="skill-list-retry" onClick={() => void skillsQuery.refetch()}>Retry</Button>
            </div>
          </Alert>
        ) : undefined}
      >
        {body}
      </CollectionPage>
    </div>
  );
}

const EMPTY_ROWS: SkillSummary[] = [];
const EMPTY_INSTALLS: SkillInstall[] = [];
