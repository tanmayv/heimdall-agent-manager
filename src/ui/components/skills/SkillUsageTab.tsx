/**
 * The Usage tab of a skill (docs/plans/skills-catalog-and-usage.md §6.3; ticket T9).
 * ------------------------------------------------------------------
 * Range selector (7 / 30 / 90 days), daily bars, loads by agent, loads by provider
 * with the capture quality THE API reports for each provider (REQ-SKILL-7: never a
 * label decided here), and the most recent load events with links.
 *
 * Shown for every source. A converted skill links to the history recorded under its
 * old memory slug, which stays readable on the archived memory skill.
 */
import React from 'react';
import { Alert, Button, EmptyState, Select, StatusPill, Table, Text, type TableColumn } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import { useGetSkillUsageQuery, useListSkillUsageEventsQuery } from '../../api/endpoints/skills';
import type { SkillDetail, SkillUsageEventView } from '../../api/skillCatalog';
import { buildRouteHash } from '../../utils/appLocation';
import { SkillUsageChart } from './SkillUsageChart';
import { formatSkillDate, memorySkillSlug, navigateTo, skillDetailHref, type ScopeNamer } from './skillModel';
import {
  QUALITY_TONE,
  USAGE_RANGES,
  agentUsageRows,
  dailyUsageSeries,
  isUsageRange,
  loadsPhrase,
  notTrackedProviders,
  providerUsageRows,
  signalLabel,
  sortUsageEvents,
  totalLoads,
  usageRange,
  type AgentUsageRow,
  type ProviderUsageRow,
  type UsageRangeDays,
} from './skillUsage';

const RECENT_EVENTS = 20;

export function SkillUsageTab({ skill, nameOf }: { skill: SkillDetail; nameOf: ScopeNamer }) {
  const [days, setDays] = React.useState<UsageRangeDays>(30);
  const range = React.useMemo(() => usageRange(days), [days]);
  const rangeLabel = `last ${days} days`;
  const base = { skill: skill.slug, from: range.from, to: range.to };
  const daily = useGetSkillUsageQuery({ ...base, groupBy: 'day' });
  const byAgent = useGetSkillUsageQuery({ ...base, groupBy: 'agent' });
  const byProvider = useGetSkillUsageQuery({ ...base, groupBy: 'provider' });
  const events = useListSkillUsageEventsQuery({ skill: skill.slug, limit: RECENT_EVENTS });

  const series = React.useMemo(() => dailyUsageSeries(daily.data?.rows || [], range.days), [daily.data, range.days]);
  const total = totalLoads(series);
  const agentName = React.useCallback((id: string) => nameOf('agent', id), [nameOf]);
  const agents = React.useMemo(() => agentUsageRows(byAgent.data, agentName), [byAgent.data, agentName]);
  const providers = React.useMemo(() => providerUsageRows(byProvider.data), [byProvider.data]);
  const untracked = notTrackedProviders(byProvider.data?.quality || daily.data?.quality || []);
  const converted = skill.source === 'memory' && Boolean(skill.skill_id) && Boolean(skill.source_ref);

  const error = daily.error || byAgent.error || byProvider.error;

  const agentColumns: TableColumn<AgentUsageRow>[] = [
    {
      key: 'agent',
      header: 'Agent',
      render: (row) => (row.agentId
        ? <a href={buildRouteHash(`/agents/${encodeURIComponent(row.agentId)}`, '')} data-debug-id={`skill-usage-agent-${row.agentId}`} className="rounded-[var(--radius-sm)] hover:underline focus-visible:shadow-focus focus-visible:outline-none">{row.name}</a>
        : row.name),
    },
    { key: 'loads', header: 'Loads', align: 'end', render: (row) => row.loads.toLocaleString('en-GB') },
  ];
  const providerColumns: TableColumn<ProviderUsageRow>[] = [
    { key: 'provider', header: 'Provider', render: (row) => <Text as="span" role="code">{row.provider}</Text> },
    { key: 'loads', header: 'Loads', align: 'end', render: (row) => row.loads.toLocaleString('en-GB') },
    {
      key: 'quality',
      header: 'Tracking',
      render: (row) => (row.quality
        ? <span data-debug-id={`skill-usage-quality-${row.provider}`}><StatusPill tone={QUALITY_TONE[row.quality]}>{row.qualityLabel}</StatusPill></span>
        : <Text as="span" role="caption" tone="muted" data-debug-id={`skill-usage-quality-${row.provider}`}>{row.qualityLabel}</Text>),
    },
  ];
  const eventColumns: TableColumn<SkillUsageEventView>[] = [
    { key: 'time', header: 'Time', render: (row) => formatSkillDate(row.occurred_at) },
    {
      key: 'agent',
      header: 'Agent',
      render: (row) => (row.agent_id
        ? <a href={buildRouteHash(`/agents/${encodeURIComponent(row.agent_id)}`, '')} className="rounded-[var(--radius-sm)] hover:underline focus-visible:shadow-focus focus-visible:outline-none" data-debug-id={`skill-usage-event-agent-${row.seq}`}>{nameOf('agent', row.agent_id) || row.agent_id}</a>
        : '—'),
    },
    {
      key: 'chain',
      header: 'Chain',
      render: (row) => (row.chain_id
        ? <a href={buildRouteHash(`/chains/${encodeURIComponent(row.chain_id)}`, '')} className="font-mono text-caption hover:underline focus-visible:shadow-focus focus-visible:outline-none" data-debug-id={`skill-usage-event-chain-${row.seq}`}>{row.chain_id}</a>
        : '—'),
    },
    {
      key: 'task',
      header: 'Task',
      render: (row) => (row.chain_id && row.task_id
        ? <a href={buildRouteHash(`/chains/${encodeURIComponent(row.chain_id)}/tasks/${encodeURIComponent(row.task_id)}`, '')} className="font-mono text-caption hover:underline focus-visible:shadow-focus focus-visible:outline-none" data-debug-id={`skill-usage-event-task-${row.seq}`}>{row.task_id}</a>
        : '—'),
    },
    { key: 'signal', header: 'Seen as', render: (row) => signalLabel(row.signal) },
  ];

  return (
    <div className="flex flex-col gap-4" data-debug-id="skill-usage">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <Text role="body" data-debug-id="skill-usage-total">
          {daily.isLoading ? 'Loading usage…' : `${loadsPhrase(total)} in the ${rangeLabel}.`}
        </Text>
        <Select
          value={String(days)}
          onChange={(next) => { if (isUsageRange(next)) setDays(Number(next) as UsageRangeDays); }}
          options={USAGE_RANGES.map((n) => ({ value: String(n), label: `Last ${n} days` }))}
          size="sm"
          aria-label="Usage range"
          data-debug-id="skill-usage-range"
        />
      </div>

      {converted ? (
        <Alert tone="info" title="Earlier loads are on the memory" data-debug-id="skill-usage-converted-note">
          <div className="flex flex-col items-start gap-2">
            <span>This skill was converted from a memory skill. Loads before the conversion stay on the archived memory skill.</span>
            <Button size="sm" variant="secondary" data-debug-id="skill-usage-open-memory-history" onClick={() => navigateTo(skillDetailHref(memorySkillSlug(skill.source_ref), 'usage'))}>
              See earlier loads
            </Button>
          </div>
        </Alert>
      ) : null}

      {error ? <Alert tone="danger" title="Couldn't load usage" data-debug-id="skill-usage-error">{apiErrorText(error)}</Alert> : null}

      {!daily.isLoading && !error && total === 0 ? (
        <EmptyState
          data-debug-id="skill-usage-empty"
          icon="activity"
          title={`Not used in the ${rangeLabel}`}
          description="A load is counted when an agent opens this skill: the Skill tool, a read of its SKILL.md, or a shell command that reads it. How completely this is seen depends on the provider."
        />
      ) : (
        <section className="flex flex-col gap-2" aria-label="Loads per day">
          <Text as="div" role="title">Loads per day</Text>
          <SkillUsageChart series={series} rangeLabel={rangeLabel} />
        </section>
      )}

      {untracked.length ? (
        <Text as="div" role="caption" tone="muted" data-debug-id="skill-usage-not-tracked">
          Not tracked: {untracked.join(', ')}. Loads by agents on {untracked.length === 1 ? 'this provider' : 'these providers'} are not counted.
        </Text>
      ) : null}

      {agents.length ? (
        <section className="flex flex-col gap-2" aria-label="Loads by agent" data-debug-id="skill-usage-agents">
          <Text as="div" role="title">By agent</Text>
          <Table columns={agentColumns} rows={agents} getRowKey={(row) => row.agentId || 'unknown'} caption="Loads by agent" />
        </section>
      ) : null}

      {providers.length ? (
        <section className="flex flex-col gap-2" aria-label="Loads by provider" data-debug-id="skill-usage-providers">
          <Text as="div" role="title">By provider</Text>
          <Table columns={providerColumns} rows={providers} getRowKey={(row) => row.provider} caption="Loads by provider" />
          <Text as="div" role="caption" tone="muted">
            Exact: every load is seen. Best-effort: a load is missed when the provider opens the skill without a visible tool call.
          </Text>
        </section>
      ) : null}

      <section className="flex flex-col gap-2" aria-label="Recent loads" data-debug-id="skill-usage-events">
        <Text as="div" role="title">Recent loads</Text>
        {events.isLoading ? <Text role="body-sm" tone="muted">Loading…</Text> : null}
        {events.error ? <Text role="body-sm" tone="muted" data-debug-id="skill-usage-events-error">Couldn&apos;t load recent loads.</Text> : null}
        {events.data && events.data.rows.length === 0 ? (
          <Text role="body-sm" tone="muted" data-debug-id="skill-usage-events-empty">No loads recorded in the last 90 days.</Text>
        ) : null}
        {events.data && events.data.rows.length ? (
          <Table
            columns={eventColumns}
            rows={sortUsageEvents(events.data.rows)}
            getRowKey={(row) => String(row.seq)}
            caption="Recent loads"
            scrollRegionLabel="Recent loads"
            minWidth="40rem"
          />
        ) : null}
      </section>
    </div>
  );
}

export default SkillUsageTab;
