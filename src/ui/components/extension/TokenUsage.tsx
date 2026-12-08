// Per-instance token usage (T3r): the instance-list context badge and the
// Runtime card's context meter, the live run's consumption and lifetime totals.
// State logic lives in tokenUsageModel.ts; these components only render it and
// render nothing when the instance JSON has no data. Context % (how full the
// window is) and consumption (tokens actually used, with cost) are shown apart.
import { Badge, Icon, ProgressBar, StatusPill } from '@ui';
import {
  resolveThresholds,
  CONTEXT_WAITING_TEXT,
  CONTEXT_ESTIMATE_TEXT,
  consumedBreakdown,
  consumptionBadge,
  contextBadge,
  contextTrackingState,
  contextUnavailableText,
  contextTone,
  costLabel,
  formatTokens,
  normalizeTokenTotals,
  normalizeTokenUsage,
  windowSourceLabel,
  type ConsumedTokens,
  type CostSource,
} from './tokenUsageModel';

const BADGE_TONE = { neutral: 'neutral', warning: 'warning', danger: 'danger' } as const;
const METER_TONE = { neutral: 'accent', warning: 'warning', danger: 'danger' } as const;

/** "Partial" / "Legacy" badge for consumption figures that include runs without real consumption; null otherwise. */
export function ConsumptionBasisBadge({ consumptionRuns, legacyRuns, debugId }: { consumptionRuns: number; legacyRuns: number; debugId: string }) {
  const badge = consumptionBadge(consumptionRuns, legacyRuns);
  if (!badge) return null;
  return (
    <Badge tone={badge.basis === 'partial' ? 'warning' : 'neutral'} title={badge.title} data-debug-id={debugId} data-consumption-basis={badge.basis}>
      <Icon name="info" size="sm" />
      {badge.label}
    </Badge>
  );
}

/** "~$1.23" (estimate or mixed) or "$1.23" (provider-reported), with its provenance as a tooltip; null without a cost. */
export function CostText({ usd, source, pricedAll = true, debugId, className = 'tabular-nums text-muted' }: { usd: number | null; source: CostSource; pricedAll?: boolean; debugId: string; className?: string }) {
  const label = costLabel(usd, source, pricedAll);
  if (!label) return null;
  return (
    <span data-debug-id={debugId} data-cost-source={source} data-cost-complete={label.complete ? undefined : 'false'} title={label.title} className={className}>
      {label.text}
    </span>
  );
}

/** Consumed channels as a definition list (a 2-column grid on phones, one wrapping row of label/value pairs from sm). */
export function ConsumedBreakdownList({ consumed, debugIdPrefix }: { consumed: ConsumedTokens; debugIdPrefix: string }) {
  const rows: Array<[string, string, number, string?]> = [
    ['input', 'Input', consumed.input, 'Uncached input'],
    ['cache-read', 'Cache read', consumed.cacheRead],
    ['cache-write', 'Cache write', consumed.cacheWrite],
    ['output', 'Output', consumed.output, consumed.reasoning ? `Includes ${consumed.reasoning.toLocaleString()} reasoning tokens` : undefined],
  ];
  return (
    <dl data-debug-id={`${debugIdPrefix}-breakdown`} className="grid grid-cols-2 gap-x-3 gap-y-0.5 text-caption sm:flex sm:flex-wrap sm:gap-x-5">
      {rows.map(([key, label, value, title]) => (
        <div key={key} className="flex min-w-0 items-baseline justify-between gap-2 sm:justify-start" title={title}>
          <dt className="truncate text-faint">{label}</dt>
          <dd data-debug-id={`${debugIdPrefix}-${key}`} className="tabular-nums text-muted">{formatTokens(value)}</dd>
        </div>
      ))}
    </dl>
  );
}

/** Context % pill for an instance row; null without a context figure. */
export function ContextUsageBadge({ instance, instanceId }: { instance: any; instanceId: string }) {
  const badge = contextBadge(instance);
  if (!badge) return null;
  return (
    <span data-debug-id={`live-instance-context-${instanceId}`} data-context-tone={badge.tone} data-context-state={badge.state} title={badge.tooltip}>
      <StatusPill tone={BADGE_TONE[badge.tone]}>{badge.label}</StatusPill>
    </span>
  );
}

/** Context meter (% of window, window source) for the Runtime card; null without data. */
export function ContextMeter({ instance }: { instance: any }) {
  const usage = normalizeTokenUsage(instance?.token_usage);
  if (!usage) return null;
  const source = windowSourceLabel(usage.windowSource);
  const window = usage.contextWindow ? formatTokens(usage.contextWindow) : '';
  const state = contextTrackingState(usage);
  if (state === 'unsupported') {
    return (
      <div data-debug-id="live-instance-context-meter" data-context-tone="none" data-context-state="unsupported" className="text-body-sm text-muted">
        {contextUnavailableText(instance?.provider)}
        {` · ${usage.toolCalls} tool calls, ~${formatTokens(usage.estTokensTotal)} tool tokens`}
      </div>
    );
  }
  if (usage.contextPct === null) {
    return (
      <div data-debug-id="live-instance-context-meter" data-context-tone="none" data-context-state="waiting" className="text-body-sm text-muted">
        {usage.usageSupported === true ? CONTEXT_WAITING_TEXT : 'No context reported yet'}{window ? ` · window ${window}${source ? ` (${source})` : ''}` : ''}
        {` · ${usage.toolCalls} tool calls, ~${formatTokens(usage.estTokensTotal)} tool tokens`}
      </div>
    );
  }
  const tone = contextTone(usage.contextPct, usage.warnPct, usage.rolloverPct);
  return (
    <div data-debug-id="live-instance-context-meter" data-context-tone={tone} className="mt-0.5 flex flex-col gap-1">
      <ProgressBar
        value={usage.contextPct}
        tone={METER_TONE[tone]}
        size="sm"
        label={`Context ${usage.isEstimate ? '~' : ''}${usage.contextPct}% of window`}
      />
      <div className="flex flex-wrap items-center justify-between gap-x-3 text-body-sm">
        <span className="text-primary" data-debug-id="live-instance-context-pct" data-context-estimate={usage.isEstimate ? 'true' : undefined} title={usage.isEstimate ? CONTEXT_ESTIMATE_TEXT : undefined}>
          {usage.isEstimate ? '~' : ''}{usage.contextPct}% · {usage.isEstimate ? '~' : ''}{formatTokens(usage.effectiveContextTokens ?? 0)}{window ? ` / ${window}` : ''} tokens
        </span>
        <span className="text-muted" data-debug-id="live-instance-context-source" data-window-source={usage.windowSource}>
          {source ? `window: ${source}` : ''}
        </span>
      </div>
      {usage.windowMismatch ? (
        <span className="text-[11px] text-warning" data-debug-id="live-instance-window-mismatch" role="note">
          Provider reports a {formatTokens(usage.reportedWindow ?? 0)} window, which differs from the configured one by more than 10%. Set an override if this is wrong.
        </span>
      ) : null}
      <span className="text-[11px] text-muted">
        {usage.toolCalls} tool calls · ~{formatTokens(usage.estTokensTotal)} tool tokens
        {usage.outputTokensTotal !== null ? ` · ${formatTokens(usage.outputTokensTotal)} output` : ''}
        {usage.compactions ? ` · ${usage.compactions} compaction${usage.compactions === 1 ? '' : 's'}` : ''}
        {` · warn ${resolveThresholds(usage.warnPct, usage.rolloverPct).warnPct}%, rollover ${resolveThresholds(usage.warnPct, usage.rolloverPct).rolloverPct}%`}
      </span>
    </div>
  );
}

/**
 * The live run's consumption (tokens actually used, each once, with cost) for
 * the Runtime card; null when the bridge reports none (older bridge). It is a
 * separate figure from the context meter, which shows only how full the window is.
 */
export function RunConsumptionSummary({ instance }: { instance: any }) {
  const c = normalizeTokenUsage(instance?.token_usage)?.consumption;
  if (!c) return null;
  return (
    <div data-debug-id="live-instance-run-consumption" className="mt-0.5 flex flex-col gap-1">
      <div className="flex flex-wrap items-baseline justify-between gap-x-3 text-body-sm">
        <span className="text-primary" title={consumedBreakdown(c)}>
          <span data-debug-id="live-instance-run-consumed" className="tabular-nums">{formatTokens(c.total)}</span>
          {` tokens consumed this run${c.requests ? ` · ${c.requests} request${c.requests === 1 ? '' : 's'}` : ''}`}
        </span>
        <CostText usd={c.costUsd} source={c.costSource} pricedAll={c.pricedAll} debugId="live-instance-run-cost" />
      </div>
      <ConsumedBreakdownList consumed={c} debugIdPrefix="live-instance-run" />
    </div>
  );
}

/** Lifetime totals across runs (added at every hub stop/restart); null before the first. */
export function TokenTotalsSummary({ instance }: { instance: any }) {
  const totals = normalizeTokenTotals(instance?.token_totals);
  if (!totals) return null;
  const runs = `${totals.runsCounted} run${totals.runsCounted === 1 ? '' : 's'} counted`;
  if (totals.consumed) {
    const c = totals.consumed;
    return (
      <div data-debug-id="live-instance-token-totals" data-consumption="true" className="mt-0.5 flex flex-col gap-1">
        <div className="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1 text-body-sm">
          <span className="flex flex-wrap items-center gap-x-2 gap-y-1 text-primary" title={consumedBreakdown(c)}>
            <span>
              <span data-debug-id="live-instance-total-consumed" className="tabular-nums">{formatTokens(c.total)}</span>
              {` consumed · ${runs}`}
            </span>
            <ConsumptionBasisBadge consumptionRuns={totals.consumptionRuns} legacyRuns={totals.legacyRuns} debugId="live-instance-total-basis" />
          </span>
          <CostText usd={totals.costUsd} source={totals.costSource} pricedAll={totals.pricedAll} debugId="live-instance-total-cost" />
        </div>
        <ConsumedBreakdownList consumed={c} debugIdPrefix="live-instance-total-consumed" />
      </div>
    );
  }
  // No run reported consumption (older bridge or hub): the old figures, marked legacy.
  return (
    <div className="mt-0.5 flex flex-col items-start gap-1">
      <ConsumptionBasisBadge consumptionRuns={0} legacyRuns={totals.runsCounted} debugId="live-instance-total-basis" />
      <dl data-debug-id="live-instance-token-totals" className="grid w-full grid-cols-2 gap-x-3 gap-y-0.5 text-body-sm">
        <dt className="text-muted">Context (sum of runs)</dt>
        <dd className="text-primary" data-debug-id="live-instance-total-context">{formatTokens(totals.totalContextTokens)}</dd>
        <dt className="text-muted">Est. tool tokens</dt>
        <dd className="text-primary" data-debug-id="live-instance-total-tool">{formatTokens(totals.totalEstToolTokens)}</dd>
        <dt className="text-muted">Output tokens</dt>
        <dd className="text-primary" data-debug-id="live-instance-total-output">{formatTokens(totals.totalOutputTokens)}</dd>
        <dt className="text-muted">Runs counted</dt>
        <dd className="text-primary" data-debug-id="live-instance-total-runs">{totals.runsCounted}</dd>
      </dl>
    </div>
  );
}
