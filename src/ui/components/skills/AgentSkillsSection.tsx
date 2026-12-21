/**
 * The "Skills" section of the agent detail page (docs/plans/skills-catalog-and-usage.md
 * §6.6; ticket T9): the agent's effective skills with what decided each one and its
 * loads in the last 30 days.
 * ------------------------------------------------------------------
 * Built-in and catalog skills come from `GET /api/v1/skill-effective`; memory skills
 * are merged in from the owner's active skill memories (the route leaves them out,
 * because their targeting also depends on the launching bridge and project). Built-in
 * skills are folded behind a toggle: every agent has the same ones.
 */
import React from 'react';
import { Badge, Button, ResourceSectionCard, Spinner, StatusPill, Text, useMemoryScopeCatalog } from '@ui';
import { memoryApi } from '../../api/endpoints/memory';
import { useGetSkillEffectiveQuery, useGetSkillUsageQuery } from '../../api/endpoints/skills';
import { AGENT_SKILL_STATE_LABEL, agentSkillRows, loadsBySlug, type AgentSkillRow, type AgentSkillState } from './agentSkills';
import { scopeNamerFor, skillDetailHref } from './skillModel';
import { usageRange, utcDay } from './skillUsage';

const STATE_TONE: Record<AgentSkillState, 'success' | 'neutral' | 'info'> = {
  delivered: 'success',
  excluded: 'neutral',
  conditional: 'info',
};

/** The owner's skill memories fit in one page (they are curated, not bulk data). */
const MEMORY_SKILLS_LIMIT = 200;

function SkillRow({ row }: { row: AgentSkillRow }) {
  return (
    <li className="flex flex-wrap items-center gap-2 border-t border-subtle py-1.5 first:border-0 first:pt-0" data-debug-id={`agent-skill-row-${row.slug}`}>
      <a
        href={skillDetailHref(row.slug)}
        data-debug-id={`agent-skill-open-${row.slug}`}
        className="flex min-w-0 flex-1 flex-col rounded-[var(--radius-sm)] focus-visible:shadow-focus focus-visible:outline-none"
      >
        <Text as="span" role="code" className="truncate">{row.slug}</Text>
        <Text as="span" role="caption" tone="muted" className="truncate">{row.decidedBy}</Text>
      </a>
      <Badge>{row.sourceLabel}</Badge>
      <StatusPill tone={STATE_TONE[row.state]}>{AGENT_SKILL_STATE_LABEL[row.state]}</StatusPill>
      <Text as="span" role="caption" tone="muted" className="w-24 text-right" data-debug-id={`agent-skill-loads-${row.slug}`}>
        {row.loads30d ? `${row.loads30d.toLocaleString('en-GB')} in 30 days` : 'Not used'}
      </Text>
    </li>
  );
}

export function AgentSkillsSection({ agentId, templateId }: { agentId: string; templateId: string }) {
  const catalog = useMemoryScopeCatalog();
  const nameOf = React.useMemo(() => scopeNamerFor(catalog), [catalog]);
  const [showBuiltins, setShowBuiltins] = React.useState(false);
  const effective = useGetSkillEffectiveQuery({ agentId }, { skip: !agentId });
  const memories = memoryApi.endpoints.listMemories.useQuery(
    { type: 'skill', status: 'active', agentId, ...(templateId ? { templateId } : {}), limit: MEMORY_SKILLS_LIMIT },
    { skip: !agentId },
  );
  const today = utcDay(Date.now());
  const range = React.useMemo(() => usageRange(30), [today]);
  const usage = useGetSkillUsageQuery({ agentId, groupBy: 'skill', from: range.from, to: range.to }, { skip: !agentId });

  const rows = React.useMemo(
    () => agentSkillRows(effective.data, memories.data?.items || [], loadsBySlug(usage.data), agentId, templateId, nameOf),
    [effective.data, memories.data, usage.data, agentId, templateId, nameOf],
  );
  const added = rows.filter((row) => row.source !== 'builtin');
  const builtins = rows.filter((row) => row.source === 'builtin');

  let body: React.ReactNode;
  if (effective.isLoading) {
    body = (
      <div className="flex items-center gap-2" data-debug-id="agent-skills-loading">
        <Spinner size="sm" />
        <Text as="span" role="body-sm" tone="muted">Loading…</Text>
      </div>
    );
  } else if (effective.error) {
    body = <Text as="div" role="body-sm" tone="muted" data-debug-id="agent-skills-failed">Couldn&apos;t load this agent&apos;s skills right now.</Text>;
  } else {
    body = (
      <div className="flex flex-col gap-3">
        {added.length ? (
          <ul className="m-0 flex list-none flex-col p-0" data-debug-id="agent-skills">
            {added.map((row) => <SkillRow key={row.slug} row={row} />)}
          </ul>
        ) : (
          <Text as="div" role="body-sm" tone="muted" data-debug-id="agent-skills-empty">
            No added or memory skills reach this agent. It has the built-in skills only.
          </Text>
        )}
        {memories.error ? (
          <Text as="div" role="caption" tone="muted" data-debug-id="agent-skills-memory-failed">Memory skills couldn&apos;t be loaded.</Text>
        ) : null}
        {builtins.length ? (
          <div className="flex flex-col gap-2">
            <Button
              size="sm"
              variant="ghost"
              aria-expanded={showBuiltins}
              data-debug-id="agent-skills-builtins-toggle"
              onClick={() => setShowBuiltins(!showBuiltins)}
            >
              {showBuiltins ? 'Hide built-in skills' : `Show ${builtins.length} built-in skills`}
            </Button>
            {showBuiltins ? (
              <ul className="m-0 flex list-none flex-col p-0" data-debug-id="agent-skills-builtins">
                {builtins.map((row) => <SkillRow key={row.slug} row={row} />)}
              </ul>
            ) : null}
          </div>
        ) : null}
      </div>
    );
  }

  return (
    <ResourceSectionCard
      title="Skills"
      subtitle="What this agent receives at launch, what decided it, and loads in the last 30 days."
      dataDebugId="agent-view-skills-card"
    >
      {body}
    </ResourceSectionCard>
  );
}

export default AgentSkillsSection;
