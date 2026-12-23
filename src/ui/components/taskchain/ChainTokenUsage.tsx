// Chain token usage in the Progress panel (T10, REQ-TTU-7; redesigned in
// REQ-TTU-10 per the user's spec artifact://art_18f3e8f59f68e54c).
//
// The panel's Token usage row always shows the chain total, so the panel reads
// the chain through useChainTokenUsage (the one ?include=tasks query per chain,
// shared with the ticket board and the ticket card) and passes the result to
// ChainTokenUsageFigure (the row's right side) and, when the row is open, to
// ChainTokenUsageGroupedView: a By ticket / By agent switch over one-line rows
// (name, tokens, cost). The views are pure apart from their open/closed state;
// state logic lives in chainTokenUsageModel.ts and taskTokenUsageModel.ts.
import React from 'react';
import { Tab, Tabs, TabsList } from '@ui';
import { useGetTaskChainTokenUsageByTaskQuery } from '../../api/endpoints/taskChains';
import { retainChainTokenUsageView } from '../../api/chainTokenUsageRefresh';
import { UsageFigure } from '../tasks/TicketUsageCard';
import { ChainTaskTokenUsageView, UsageRow, reconciliationNote } from './ChainTaskTokenUsage';
import { normalizeChainTaskTokenUsage, type ChainTaskTokenRow, type ChainTaskTokenUsage } from './taskTokenUsageModel';
import { CONTEXT_ESTIMATE_TEXT, consumedBreakdown, costLabel, formatTokens } from '../extension/tokenUsageModel';
import {
  normalizeChainTokenUsage,
  type ChainTokenAgent,
  type ChainTokenFigures,
  type ChainTokenUsage,
} from './chainTokenUsageModel';

/** Tooltip: what the total is made of, its cost provenance and the run counts. */
export function figuresTitle(f: ChainTokenFigures): string {
  const parts: string[] = [];
  if (f.consumed) {
    const legacy = Math.max(f.totalTokens - f.consumed.total, 0);
    parts.push(`${f.totalTokens.toLocaleString()} tokens consumed = ${consumedBreakdown(f.consumed)}${f.legacyRuns ? ` + legacy ${formatTokens(legacy)} (context + output of ${f.legacyRuns} older run${f.legacyRuns === 1 ? '' : 's'})` : ''}`);
  } else {
    parts.push(`${f.totalTokens.toLocaleString()} tokens = context ${f.contextTokens.toLocaleString()} (sum of runs) + output ${f.outputTokens.toLocaleString()} (legacy figure, not consumption)`);
  }
  const cost = costLabel(f.costUsd, f.costSource, f.pricedAll);
  if (cost) parts.push(`${cost.text}: ${cost.title}`);
  if (f.toolCalls !== null) parts.push(toolCallsLabel(f.toolCalls));
  parts.push(`~${f.estToolTokens.toLocaleString()} est. tool tokens`, `${f.runs} run${f.runs === 1 ? '' : 's'}`);
  return parts.join(' · ');
}

function toolCallsLabel(calls: number): string {
  return `${calls.toLocaleString()} tool call${calls === 1 ? '' : 's'}`;
}

function plural(n: number, word: string): string {
  return `${n} ${word}${n === 1 ? '' : 's'}`;
}

/** An agent's opened line: instances (and how many are live), runs and tool calls (when the hub sends them). */
export function agentActivityText(agent: ChainTokenAgent): string {
  const parts = [plural(agent.instances.length, 'instance')];
  if (agent.liveInstances) parts.push(`${agent.liveInstances} live`);
  parts.push(plural(agent.lifetime.runs, 'run'));
  if (agent.lifetime.toolCalls !== null) parts.push(toolCallsLabel(agent.lifetime.toolCalls));
  return parts.join(' · ');
}

/* Data -------------------------------------------------------------------- */

export interface ChainTokenUsageData {
  usage: ChainTokenUsage | null;
  byTask: ChainTaskTokenUsage | null;
  loading: boolean;
  error: boolean;
  retry: () => void;
}

/**
 * The chain's token usage for the Progress panel: the ?include=tasks chain
 * query (one fetch per chain). viewing registers a token-usage viewer, so
 * token events refresh it (paced, api/chainTokenUsageRefresh.ts); pass false
 * while the panel's pane is hidden, so a hidden pane causes no refetch, and the
 * stale-on-show refetch catches up when it is shown again.
 */
export function useChainTokenUsage(chainId: string, viewing: boolean): ChainTokenUsageData {
  const { data, error, isLoading, isFetching, isUninitialized, refetch } = useGetTaskChainTokenUsageByTaskQuery({ chainId }, { skip: !chainId });
  const usage = React.useMemo(() => normalizeChainTokenUsage(data), [data]);
  const byTask = React.useMemo(() => normalizeChainTaskTokenUsage(data), [data]);
  const fetchingRef = React.useRef(isFetching);
  fetchingRef.current = isFetching;
  React.useEffect(() => {
    if (!chainId || !viewing) return undefined;
    const view = retainChainTokenUsageView(chainId);
    if (view.stale && !fetchingRef.current) refetch();
    return view.release;
  }, [chainId, viewing]);
  return {
    usage,
    byTask,
    loading: !!chainId && !data && !error && (isLoading || isUninitialized || isFetching),
    error: !!error && !data,
    retry: () => { if (chainId) refetch(); },
  };
}

/** Whether the row has anything to open (not loading, not failed, not 0). */
export function chainTokenUsageOpenable(data: Pick<ChainTokenUsageData, 'usage' | 'loading' | 'error'>): boolean {
  return !data.loading && !data.error && !!data.usage && data.usage.hasData;
}

/**
 * The right side of the panel's Token usage row: the chain total ("13M ·
 * ~$10.18"), or Loading…, 0, or Couldn't load + Retry. Only the total opens;
 * the host renders the row as a button only when chainTokenUsageOpenable.
 */
export function ChainTokenUsageFigure({ data }: { data: ChainTokenUsageData }) {
  if (data.loading) return <span data-debug-id="chain-token-usage-loading" aria-busy="true" className="text-body-sm text-muted">Loading…</span>;
  if (data.error) {
    return (
      <span data-debug-id="chain-token-usage-error" className="flex items-center gap-2 text-body-sm text-muted">
        Couldn&apos;t load
        <button
          type="button"
          onClick={data.retry}
          data-debug-id="chain-token-usage-retry-btn"
          className="inline-flex min-h-11 items-center rounded-sm px-1 font-medium text-accent hover:underline focus-visible:outline-none focus-visible:shadow-focus sm:min-h-0"
        >
          Retry
        </button>
      </span>
    );
  }
  if (!data.usage || !data.usage.hasData) {
    return <span data-debug-id="chain-token-usage-empty" title="No token usage reported on this chain yet" className="text-body-sm font-medium tabular-nums text-primary">0</span>;
  }
  return <UsageFigure figures={data.usage.total} debugId="chain-token-usage-total" />;
}

/* By agent ---------------------------------------------------------------- */

const CONTEXT_TONE = { neutral: 'text-muted', warning: 'text-warning', danger: 'text-danger' } as const;

/** "9% context" beside a live agent's name, toned at the warn/rollover thresholds. */
function AgentContext({ agent }: { agent: ChainTokenAgent }) {
  const c = agent.context;
  if (!c || agent.liveInstances <= 0) return null;
  const tilde = c.isEstimate ? '~' : '';
  const window = c.window ? ` / ${formatTokens(c.window)}` : '';
  return (
    <span
      data-debug-id={`chain-token-usage-agent-context-${agent.agentId}`}
      data-context-tone={c.tone}
      title={`Current context ${tilde}${formatTokens(c.tokens)}${window} tokens${c.isEstimate ? ` · ${CONTEXT_ESTIMATE_TEXT}` : ''}`}
      className={`ml-2 text-label tabular-nums ${CONTEXT_TONE[c.tone]}`}
    >
      {`${tilde}${c.pct}% context`}
    </span>
  );
}

/** The By agent list: one line per agent; opened, its activity and its instances. */
export function ChainTokenUsageAgentsView({ usage, defaultOpen = [] }: { usage: ChainTokenUsage; defaultOpen?: string[] }) {
  const [open, setOpen] = React.useState<ReadonlySet<string>>(() => new Set(defaultOpen));
  const toggle = (key: string) => setOpen((s) => { const next = new Set(s); if (next.has(key)) next.delete(key); else next.add(key); return next; });
  return (
    <ul data-debug-id="chain-token-usage-agents" className="flex flex-col">
      {usage.agents.map((agent) => {
        const key = agent.agentId || agent.name;
        return (
          <UsageRow
            key={key}
            debugId={`chain-token-usage-agent-${agent.agentId}`}
            name={<><span title={agent.agentId}>{agent.name}</span><AgentContext agent={agent} /></>}
            figures={agent.lifetime}
            title={agent.hasData ? figuresTitle(agent.lifetime) : 'No token data reported'}
            open={open.has(key)}
            onToggle={() => toggle(key)}
          >
            <span data-debug-id={`chain-token-usage-agent-activity-${agent.agentId}`} className="tabular-nums">{agentActivityText(agent)}</span>
            {agent.instances.map((inst) => (
              <span key={inst.instanceId} data-debug-id={`chain-token-usage-instance-${inst.instanceId}`} title={inst.hasData ? figuresTitle(inst.lifetime) : inst.instanceId} className="flex min-w-0 items-baseline justify-between gap-3">
                <span className="min-w-0 truncate">{`${inst.displayName || inst.instanceId} · ${inst.runtimeStatus || 'unknown'}`}</span>
                <span className="shrink-0 tabular-nums">{inst.hasData ? formatTokens(inst.lifetime.totalTokens) : '0'}</span>
              </span>
            ))}
          </UsageRow>
        );
      })}
    </ul>
  );
}

/* The switch -------------------------------------------------------------- */

export type ChainTokenGrouping = 'task' | 'agent';

const LEGACY_NOTE = 'Some runs come from older bridges that report context + output instead of consumption, with no cost.';

/** The one muted line about legacy/partial figures or a reconciliation difference, or null. */
export function chainUsageNote(usage: ChainTokenUsage, byTask: ChainTaskTokenUsage | null, grouping: ChainTokenGrouping): string | null {
  if (grouping === 'task' && byTask) {
    const rec = reconciliationNote(byTask);
    if (rec) return rec;
  }
  return usage.total.partial ? LEGACY_NOTE : null;
}

/**
 * The opened Token usage row: By ticket / By agent (By ticket first and the
 * default). Without a by_task member (a hub before REQ-TTU-3) only the By
 * agent list is shown, with no switch. The chain total is in the row's header.
 */
export function ChainTokenUsageGroupedView({ usage, byTask, grouping, onGroupingChange, taskLabel, onOpenTicket, defaultOpen }: {
  usage: ChainTokenUsage | null;
  byTask: ChainTaskTokenUsage | null;
  grouping: ChainTokenGrouping;
  onGroupingChange: (grouping: ChainTokenGrouping) => void;
  taskLabel?: (row: ChainTaskTokenRow) => React.ReactNode;
  onOpenTicket?: (taskId: string) => void;
  /** Rows to render opened (task ids, 'no-task', agent ids): tests and static renders. */
  defaultOpen?: string[];
}) {
  if (!usage || !usage.hasData) return null;
  const shown: ChainTokenGrouping = byTask ? grouping : 'agent';
  const note = chainUsageNote(usage, byTask, shown);
  return (
    <div data-debug-id="chain-token-usage-grouped" data-grouping={shown} className="flex flex-col gap-1.5">
      {byTask ? (
        <Tabs value={shown} onChange={(v) => onGroupingChange(v === 'agent' ? 'agent' : 'task')} variant="segmented">
          <TabsList label="Group token usage" className="w-full">
            <Tab value="task" className="min-h-11 flex-1 sm:min-h-8" data-debug-id="chain-token-usage-grouping-task">By ticket</Tab>
            <Tab value="agent" className="min-h-11 flex-1 sm:min-h-8" data-debug-id="chain-token-usage-grouping-agent">By agent</Tab>
          </TabsList>
        </Tabs>
      ) : null}
      {shown === 'task' && byTask
        ? <ChainTaskTokenUsageView byTask={byTask} taskLabel={taskLabel} onOpenTicket={onOpenTicket} defaultOpen={defaultOpen} />
        : <ChainTokenUsageAgentsView usage={usage} defaultOpen={defaultOpen} />}
      {note ? <p data-debug-id="chain-token-usage-note" className="px-2 text-label text-muted">{note}</p> : null}
    </div>
  );
}

/** The opened section's body for a host: holds the grouping (By ticket on open). */
export function ChainTokenUsageSection({ data, taskLabel, onOpenTicket }: {
  data: ChainTokenUsageData;
  taskLabel?: (taskId: string, title: string) => React.ReactNode;
  onOpenTicket?: (taskId: string) => void;
}) {
  const [grouping, setGrouping] = React.useState<ChainTokenGrouping>('task');
  const label = React.useCallback(
    (row: ChainTaskTokenRow) => (taskLabel ? taskLabel(row.taskId, row.title) : undefined),
    [taskLabel],
  );
  return (
    <section data-debug-id="chain-token-usage" className="min-w-0 text-left">
      <ChainTokenUsageGroupedView
        usage={data.usage}
        byTask={data.byTask}
        grouping={grouping}
        onGroupingChange={setGrouping}
        taskLabel={taskLabel ? label : undefined}
        onOpenTicket={onOpenTicket}
      />
    </section>
  );
}
