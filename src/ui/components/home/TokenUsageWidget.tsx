import { useState } from 'react';
import { Badge, Button, Link, Text } from '@ui';
import { useGetHomeTokenUsageQuery } from '../../api/endpoints/home';
import { providerDisplayName } from '../agentSettings/RuntimeSection';
import { formatTokens } from '../extension/tokenUsageModel';
import { HomeSelect } from './HomeSelect';
import { recallSettingsHref } from './RecallWidget';
import {
  TOKEN_USAGE_ALL_BRIDGES, TOKEN_USAGE_RANGES, tokenUsageCost, tokenUsageView,
  type TokenUsageCounts, type TokenUsageData, type TokenUsageDays, type TokenUsagePoint, type WidgetResource,
} from './widgetData';
import { WidgetHeading, WidgetState } from './WidgetShared';

/** Usage arrives in 30-minute telemetry windows; polling faster only repeats the same data. */
const TOKEN_USAGE_POLL_MS = 5 * 60 * 1000;

/** Total tokens per bucket over the range, oldest left. Zero buckets sit on the axis. */
export function TokenUsageSparkline({ series, label }: { series: TokenUsagePoint[]; label: string }) {
  const width = 600, height = 64, pad = 4;
  if (series.length < 2) return null;
  const top = Math.max(...series.map((point) => point.tokens), 1);
  const x = (i: number) => pad + (width - 2 * pad) * i / (series.length - 1);
  const y = (value: number) => height - pad - (height - 2 * pad) * (value / top);
  const line = series.map((point, i) => `${i ? 'L' : 'M'}${x(i).toFixed(1)} ${y(point.tokens).toFixed(1)}`).join(' ');
  return <svg className="home-recall-sparkline" viewBox={`0 0 ${width} ${height}`} preserveAspectRatio="none" role="img" aria-label={label} data-debug-id="home-token-usage-sparkline">
    <line x1={pad} x2={width - pad} y1={height - pad} y2={height - pad} className="home-recall-axis" />
    <path d={line} className="home-recall-line-p95" vectorEffect="non-scaling-stroke" />
  </svg>;
}

const BREAKDOWN: { key: keyof TokenUsageCounts; label: string }[] = [
  { key: 'input', label: 'Input' },
  { key: 'cacheRead', label: 'Cache read' },
  { key: 'cacheWrite', label: 'Cache write' },
  { key: 'output', label: 'Output' },
  { key: 'reasoning', label: 'Reasoning' },
];

function UsageRow({ name, counts, debugId, total = false }: { name: string; counts: TokenUsageCounts; debugId: string; total?: boolean }) {
  const cost = tokenUsageCost(counts);
  return <div className={`home-token-usage-row${total ? ' home-token-usage-total' : ''}`} data-debug-id={debugId}>
    <Text role={total ? 'label' : 'title'} className="home-token-usage-name">{name}</Text>
    <Text role="heading" className="home-stat-value home-token-usage-tokens" title={`${counts.total.toLocaleString('en-GB')} tokens`}>{formatTokens(counts.total)}</Text>
    <span className="home-token-usage-cost" title={cost.title}>
      <Text role="body-sm" data-debug-id={`${debugId}-cost`}>{cost.text}</Text>
      {cost.estimate && <Badge tone="warning" data-debug-id={`${debugId}-estimate`}>Estimate</Badge>}
    </span>
    <span className="home-token-usage-breakdown">
      {BREAKDOWN.map((part) => <Text key={part.key} role="caption" tone="muted">{part.label} {formatTokens(counts[part.key])}</Text>)}
    </span>
  </div>;
}

export function TokenUsageBody({ data, bridgeId, now }: { data: TokenUsageData; bridgeId: string; now: number }) {
  const view = tokenUsageView(data, bridgeId, now);
  const range = TOKEN_USAGE_RANGES.find((item) => item.days === data.days)!;
  if (view.state === 'off') {
    const bridge = data.bridges.find((item) => item.id === view.bridgeId);
    return <div className="home-widget-state" data-debug-id="home-token-usage-opted-out">
      <Text role="title">{bridge ? 'Telemetry is off for this bridge' : 'Telemetry is off for every bridge'}</Text>
      <Text role="body-sm" tone="muted">Token usage needs opt-in telemetry: counts, timings and sizes only, sent once every 30 minutes. No prompts or model text leave the bridge.</Text>
      <Link href={bridge ? recallSettingsHref(bridge.id) : '#/settings/bridges'} data-debug-id="home-token-usage-settings-link">{bridge ? `Open bridge settings for ${bridge.label}` : 'Open bridge settings'}</Link>
    </div>;
  }
  if (view.state === 'empty') return <div className="home-widget-state" data-debug-id="home-token-usage-empty">
    <Text role="title">No token usage yet in {range.span}</Text>
    <Text role="body-sm" tone="muted">Telemetry is on. Usage appears after agents run: the bridge sends each 30-minute window a few minutes after it closes.</Text>
  </div>;
  const peak = Math.max(...view.series.map((point) => point.tokens));
  return <>
    <div className="home-token-usage-list" role="list" aria-label="Token usage by provider">
      {view.providers.map((entry) => <div role="listitem" key={entry.provider}>
        <UsageRow name={providerDisplayName(entry.provider)} counts={entry} debugId={`home-token-usage-provider-${entry.provider}`} />
      </div>)}
    </div>
    <UsageRow name="Total" counts={view.totals} debugId="home-token-usage-totals" total />
    <div className="home-recall-trend">
      <TokenUsageSparkline series={view.series}
        label={`Tokens over ${range.span}: ${view.totals.total.toLocaleString('en-GB')} in total, at most ${peak.toLocaleString('en-GB')} per ${view.bucketMs >= 86400000 ? 'day' : view.bucketMs >= 3600000 ? `${view.bucketMs / 3600000} hours` : '30 minutes'}.`} />
    </div>
    <footer className="home-widget-footer">
      <Text role="caption" tone="muted">Total tokens, {range.span}</Text>
      <Text role="caption" tone="muted">{view.bucketMs >= 86400000 ? 'Per day' : view.bucketMs >= 3600000 ? `Per ${view.bucketMs / 3600000} hours` : 'Per 30 minutes'}, peak {formatTokens(peak)}</Text>
    </footer>
  </>;
}

export interface TokenUsageWidgetProps {
  resource?: WidgetResource<TokenUsageData>;
  /** Range end clock (fixtures pin it for stable screenshots). */
  now?: number;
  /** Fixtures pick the range of their supplied data. */
  onDaysChange?: (days: TokenUsageDays) => void;
}
export function TokenUsageWidget({ resource: supplied, now = Date.now(), onDaysChange }: TokenUsageWidgetProps = {}) {
  const [days, setDays] = useState<TokenUsageDays>(1);
  const [picked, setPicked] = useState<string>(TOKEN_USAGE_ALL_BRIDGES);
  const query = useGetHomeTokenUsageQuery(days, { skip: Boolean(supplied), pollingInterval: TOKEN_USAGE_POLL_MS });
  const resource: WidgetResource<TokenUsageData> = supplied || (query.isError ? { status: 'error', message: 'Unable to load token usage' }
    : query.currentData ? { status: 'ready', data: query.currentData } : { status: 'loading' });
  const data = resource.status === 'ready' ? resource.data : undefined;
  // Keep a valid explicit choice; a bridge that disappears falls back to All bridges.
  const bridgeId = data?.bridges.some((bridge) => bridge.id === picked) ? picked : TOKEN_USAGE_ALL_BRIDGES;
  const shownDays = data?.days ?? days;
  const chooseDays = (next: TokenUsageDays) => { setDays(next); onDaysChange?.(next); };
  return <section data-debug-id="home-widget-token-usage" className="home-recall home-token-usage" aria-labelledby="home-token-usage-title">
    <WidgetHeading id="home-token-usage-title" title="Token usage by provider">
      {data && data.bridges.length > 0 && <HomeSelect value={bridgeId} onChange={setPicked} aria-label="Bridge" data-debug-id="home-token-usage-bridge" className="home-recall-bridge-select"
        options={[{ value: TOKEN_USAGE_ALL_BRIDGES, label: 'All bridges' },
          ...data.bridges.map((bridge) => ({ value: bridge.id, label: bridge.enabled ? bridge.label : `${bridge.label} (telemetry off)` }))]} />}
      <div className="home-metric-switch" role="group" aria-label="Range">{TOKEN_USAGE_RANGES.map((item) =>
        <Button key={item.days} size="sm" variant="ghost" aria-pressed={shownDays === item.days} data-debug-id={`home-token-usage-range-${item.days}`} onClick={() => chooseDays(item.days)}>{item.label}</Button>)}</div>
    </WidgetHeading>
    <div className="home-card">
      {resource.status !== 'ready' ? <WidgetState status={resource.status} name="Token usage" message={resource.status === 'error' ? resource.message : undefined} onRetry={supplied ? undefined : () => { void query.refetch(); }} />
        : !data!.bridges.length ? <div className="home-widget-state"><Text role="body-sm" tone="muted">No bridges yet</Text><Link data-debug-id="home-token-usage-add-bridge" href="#/settings/bridges">Add bridge</Link></div>
          : <TokenUsageBody data={data!} bridgeId={bridgeId} now={now} />}
    </div>
  </section>;
}
export default TokenUsageWidget;
