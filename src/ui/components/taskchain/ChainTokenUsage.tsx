// Task chain overview: token usage per agent and chain total (T10). The view is
// pure (ChainTokenUsageView renders a normalized payload); the section wires
// the hub query. State logic lives in chainTokenUsageModel.ts.
import React from 'react';
import { ProgressBar, StatusPill, Text } from '@ui';
import { useGetTaskChainTokenUsageQuery } from '../../api/endpoints/taskChains';
import { retainChainTokenUsageView } from '../../api/chainTokenUsageRefresh';
import { CONTEXT_ESTIMATE_TEXT, CONTEXT_WAITING_TEXT, consumedBreakdown, contextUnavailableText, costLabel, formatTokens } from '../extension/tokenUsageModel';
import { ConsumedBreakdownList, ConsumptionBasisBadge, CostText } from '../extension/TokenUsage';
import {
  normalizeChainTokenUsage,
  shareOfTotal,
  type ChainTokenAgent,
  type ChainTokenContext,
  type ChainTokenFigures,
  type ChainTokenInstance,
  type ChainTokenUsage,
} from './chainTokenUsageModel';

const PILL_TONE = { neutral: 'neutral', warning: 'warning', danger: 'danger' } as const;
const METER_TONE = { neutral: 'accent', warning: 'warning', danger: 'danger' } as const;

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

/** Chain total activity line: tool calls (when the hub sends them), tool-traffic estimate, runs. */
export function totalActivityText(f: ChainTokenFigures): string {
  const parts = f.toolCalls !== null ? [toolCallsLabel(f.toolCalls)] : [];
  parts.push(`~${formatTokens(f.estToolTokens)} tool tokens`, `${f.runs} run${f.runs === 1 ? '' : 's'}`);
  return parts.join(' · ');
}

/** The consumed total, with its cost (when known) underneath. */
function ConsumedCell({ figures, hasData, debugId, strong = false }: { figures: ChainTokenFigures; hasData: boolean; debugId: string; strong?: boolean }) {
  return (
    <span className="flex min-w-16 flex-col items-end text-right" title={hasData ? figuresTitle(figures) : 'No token data reported'}>
      <span data-debug-id={debugId} className={`text-body-sm tabular-nums text-primary ${strong ? 'font-semibold' : ''}`}>
        {hasData ? formatTokens(figures.totalTokens) : '—'}
      </span>
      {hasData ? (
        <CostText usd={figures.costUsd} source={figures.costSource} pricedAll={figures.pricedAll} debugId={`${debugId}-cost`} className="text-caption tabular-nums text-faint" />
      ) : null}
    </span>
  );
}

function ContextCell({ context, debugId, unsupported = false, waiting = false, provider }: { context: ChainTokenContext | null; debugId: string; unsupported?: boolean; waiting?: boolean; provider?: string }) {
  if (!context && unsupported) {
    return <span data-debug-id={debugId} data-context-state="unsupported" title={contextUnavailableText(provider)} className="text-faint">n/a</span>;
  }
  if (!context && waiting) return <span data-debug-id={debugId} data-context-state="waiting" title={CONTEXT_WAITING_TEXT} className="text-faint">…</span>;
  if (!context) return <span data-debug-id={debugId} className="text-faint">—</span>;
  const window = context.window ? ` / ${formatTokens(context.window)}` : '';
  const tilde = context.isEstimate ? '~' : '';
  return (
    <span
      data-debug-id={debugId}
      data-context-tone={context.tone}
      data-context-estimate={context.isEstimate ? 'true' : undefined}
      title={`Current context ${tilde}${formatTokens(context.tokens)}${window} tokens (${tilde}${context.pct}% of window)${context.isEstimate ? ` · ${CONTEXT_ESTIMATE_TEXT}` : ''}`}
      className="flex min-w-0 items-center gap-2"
    >
      <span className="hidden w-16 sm:block">
        <ProgressBar value={Math.min(context.pct, 100)} tone={METER_TONE[context.tone]} size="sm" label={`Context ${tilde}${context.pct}% of window`} />
      </span>
      <StatusPill tone={PILL_TONE[context.tone]}>{`${tilde}${context.pct}%`}</StatusPill>
    </span>
  );
}

function InstanceRow({ inst }: { inst: ChainTokenInstance }) {
  const name = inst.displayName || inst.instanceId;
  return (
    <li
      data-debug-id={`chain-token-usage-instance-${inst.instanceId}`}
      className="grid grid-cols-[minmax(0,1fr)_auto_auto] items-center gap-x-3 py-1 text-body-sm"
    >
      <span className="min-w-0 truncate text-muted" title={inst.instanceId}>
        {name}
        <span className="text-faint">{` · ${inst.runtimeStatus || 'unknown'}`}{inst.runCount ? ` · run ${inst.runCount}` : ''}</span>
      </span>
      <ContextCell context={inst.context} debugId={`chain-token-usage-instance-context-${inst.instanceId}`} unsupported={inst.live && inst.usageSupported === false} waiting={inst.live && inst.usageSupported === true} provider={inst.provider} />
      <ConsumedCell figures={inst.lifetime} hasData={inst.hasData} debugId={`chain-token-usage-instance-total-${inst.instanceId}`} />
    </li>
  );
}

function AgentRow({ agent, total }: { agent: ChainTokenAgent; total: ChainTokenFigures }) {
  const share = shareOfTotal(agent.lifetime, total);
  const instances = agent.instances.length;
  return (
    <li data-debug-id={`chain-token-usage-agent-${agent.agentId}`} className="border-b border-subtle last:border-b-0">
      <details>
        <summary className="grid cursor-pointer list-none grid-cols-[minmax(0,1fr)_auto_auto] items-center gap-x-3 py-2">
          <span className="min-w-0">
            <span className="flex min-w-0 items-center gap-2">
              <span className="truncate text-body-sm font-medium text-primary" title={agent.agentId}>{agent.name}</span>
              {agent.hasData ? (
                <ConsumptionBasisBadge consumptionRuns={agent.lifetime.consumptionRuns} legacyRuns={agent.lifetime.legacyRuns} debugId={`chain-token-usage-agent-basis-${agent.agentId}`} />
              ) : null}
            </span>
            <span className="block text-caption text-faint">
              {`${instances} instance${instances === 1 ? '' : 's'}`}
              {agent.liveInstances ? ` · ${agent.liveInstances} live` : ''}
              {agent.hasData ? ` · ${agent.lifetime.runs} run${agent.lifetime.runs === 1 ? '' : 's'}${agent.lifetime.toolCalls !== null ? ` · ${toolCallsLabel(agent.lifetime.toolCalls)}` : ''} · ${share}% of chain` : ' · no data yet'}
            </span>
          </span>
          <ContextCell context={agent.context} debugId={`chain-token-usage-agent-context-${agent.agentId}`} unsupported={agent.contextCapability === 'unsupported'} waiting={agent.contextCapability === 'waiting'} provider={agent.unsupportedProviders.join(', ')} />
          <ConsumedCell figures={agent.lifetime} hasData={agent.hasData} debugId={`chain-token-usage-agent-total-${agent.agentId}`} />
        </summary>
        <ul className="mb-2 ml-3 border-l border-subtle pl-3">
          {agent.instances.map((inst) => <InstanceRow key={inst.instanceId} inst={inst} />)}
        </ul>
      </details>
    </li>
  );
}

/** Pure view of a normalized payload: empty state, per-agent rows, chain total. */
export function ChainTokenUsageView({ usage }: { usage: ChainTokenUsage | null }) {
  if (!usage || !usage.hasData) {
    return (
      <Text as="p" role="body-sm" tone="muted" data-debug-id="chain-token-usage-empty">
        No token usage reported yet. Figures appear once agents on this chain run with the Heimdall extension.
      </Text>
    );
  }
  const t = usage.total;
  return (
    <div data-debug-id="chain-token-usage-table" className="flex flex-col">
      <div className="grid grid-cols-[minmax(0,1fr)_auto_auto] gap-x-3 pb-1 text-caption uppercase text-faint">
        <span>Agent</span>
        <span>Context now</span>
        <span className="min-w-16 text-right">Consumed</span>
      </div>
      <ul className="flex flex-col">
        {usage.agents.map((agent) => <AgentRow key={agent.agentId || agent.name} agent={agent} total={t} />)}
      </ul>
      <div data-debug-id="chain-token-usage-total" className="mt-1 flex flex-col gap-1 border-t border-subtle pt-2">
        <div className="grid grid-cols-[minmax(0,1fr)_auto] items-start gap-x-3">
          <span className="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
            <span className="text-body-sm font-medium text-primary">Chain total</span>
            <ConsumptionBasisBadge consumptionRuns={t.consumptionRuns} legacyRuns={t.legacyRuns} debugId="chain-token-usage-total-basis" />
            <span
              data-debug-id="chain-token-usage-total-activity"
              title="Tool calls and their estimated input + output tokens, over every run on this chain"
              className="text-caption tabular-nums text-faint"
            >
              {totalActivityText(t)}
            </span>
          </span>
          <ConsumedCell figures={t} hasData debugId="chain-token-usage-total-value" strong />
        </div>
        {/* consumptionRuns 0 = no run reported consumption: an all-zero breakdown would only mislead. */}
        {t.consumed && t.consumptionRuns > 0 ? (
          <>
            <ConsumedBreakdownList consumed={t.consumed} debugIdPrefix="chain-token-usage-total" />
            {t.legacyRuns > 0 ? (
              <span data-debug-id="chain-token-usage-total-legacy-remainder" className="text-caption text-faint">
                {`+ ${formatTokens(Math.max(t.totalTokens - t.consumed.total, 0))} legacy (context + output of ${t.legacyRuns} older run${t.legacyRuns === 1 ? '' : 's'}, no cost)`}
              </span>
            ) : null}
          </>
        ) : (
          <span data-debug-id="chain-token-usage-total-legacy" className="text-caption text-faint">
            {`context ${formatTokens(t.contextTokens)} (sum of runs) + output ${formatTokens(t.outputTokens)}`}
          </span>
        )}
      </div>
      <Text as="p" role="caption" tone="faint" className="mt-1">
        {`Consumed = uncached input + cache read + cache write + output, each token once, including the current run; it is not context. ~$ is an estimate from the pricing table; $ without ~ was reported by the provider. Context now: highest of the agent's live instances; warn ${usage.warnPct}%, rollover ${usage.rolloverPct}%.`}
      </Text>
    </div>
  );
}

/** Fetches the chain's token usage and renders the view. `embedded` drops the card chrome and title for hosts (the Chain overview panel) that supply their own section header. */
export function ChainTokenUsageSection({ chainId, embedded = false }: { chainId: string; embedded?: boolean }) {
  const { data, error, isLoading, isFetching, refetch } = useGetTaskChainTokenUsageQuery({ chainId }, { skip: !chainId });
  const usage = React.useMemo(() => normalizeChainTokenUsage(data), [data]);
  // Token events refresh this card only while it is mounted (T14,
  // api/chainTokenUsageRefresh.ts). Changes missed while it was hidden mark the
  // chain stale: refetch once on mount unless a fetch is already under way.
  const fetchingRef = React.useRef(isFetching);
  fetchingRef.current = isFetching;
  React.useEffect(() => {
    const view = retainChainTokenUsageView(chainId);
    if (view.stale && !fetchingRef.current) refetch();
    return view.release;
  }, [chainId]);
  return (
    <section
      data-debug-id="chain-token-usage"
      className={embedded ? 'min-w-0 text-left' : 'min-w-0 rounded-xl border border-subtle bg-surface p-4 text-left'}
    >
      {!embedded && <Text as="h3" role="overline" tone="faint" className="mb-2 uppercase">Token usage</Text>}
      {isLoading && !data ? (
        <Text as="p" role="body-sm" tone="muted">Loading token usage…</Text>
      ) : error && !data ? (
        <Text as="p" role="body-sm" tone="danger" data-debug-id="chain-token-usage-error">Could not load token usage.</Text>
      ) : (
        <ChainTokenUsageView usage={usage} />
      )}
    </section>
  );
}
