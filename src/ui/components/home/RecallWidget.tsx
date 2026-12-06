import { useState } from 'react';
import { Link, StatusPill, Text, type Tone } from '@ui';
import { useGetHomeRecallQuery } from '../../api/endpoints/home';
import { buildRouteHash } from '../../utils/appLocation';
import { HomeSelect } from './HomeSelect';
import type { RecallBridge, RecallData, RecallPoint, RecallStatus, WidgetResource } from './widgetData';
import { Legend, WidgetHeading, WidgetStat, WidgetState } from './WidgetShared';

const STATUS: Record<RecallStatus, { label: string; tone: Tone }> = {
  ready: { label: 'Ready', tone: 'success' },
  warming: { label: 'Warming up', tone: 'warning' },
  unavailable: { label: 'Unavailable', tone: 'danger' },
  off: { label: 'No embedding model', tone: 'neutral' },
};
/** Recall data has a 30-minute grain; polling faster only repeats the same window. */
const RECALL_POLL_MS = 5 * 60 * 1000;

export function formatMs(value: number | null): string {
  if (value === null) return 'No queries';
  return `${value < 10 ? value.toFixed(1).replace(/\.0$/, '') : Math.round(value).toLocaleString('en-GB')} ms`;
}
export function formatBytes(value: number | null): string {
  if (value === null) return 'Not running';
  const units = ['B', 'KB', 'MB', 'GB'];
  let index = 0, scaled = value;
  while (scaled >= 1024 && index < units.length - 1) { scaled /= 1024; index++; }
  return `${scaled >= 100 || index === 0 ? Math.round(scaled) : scaled.toFixed(1)} ${units[index]}`;
}
export function updatedLabel(updatedAt: number, now: number): string {
  const minutes = Math.max(0, Math.round((now - updatedAt) / 60000));
  if (minutes < 1) return 'Updated just now';
  if (minutes < 60) return `Updated ${minutes} min ago`;
  const hours = Math.floor(minutes / 60);
  return hours < 24 ? `Updated ${hours} h ago` : `Updated ${Math.floor(hours / 24)} d ago`;
}
export function recallSettingsHref(bridgeId: string): string {
  return buildRouteHash('/settings/bridges', `bridge=${encodeURIComponent(bridgeId)}`);
}

/** p95 (and p50) per window, oldest left. Windows without queries leave a gap. */
export function RecallSparkline({ series, windowMs, label }: { series: RecallPoint[]; windowMs: number; label: string }) {
  const width = 600, height = 64, pad = 4;
  const points = series.filter((point) => point.p95 !== null);
  if (!points.length) return null;
  const first = series[0].start, last = series[series.length - 1].start;
  const span = Math.max(last - first, windowMs);
  const top = Math.max(...points.map((point) => point.p95!), 1);
  const x = (start: number) => pad + (width - 2 * pad) * (series.length === 1 ? 1 : (start - first) / span);
  const y = (value: number) => height - pad - (height - 2 * pad) * (value / top);
  const path = (pick: (point: RecallPoint) => number | null) => {
    let d = '', previous: number | null = null;
    for (const point of series) {
      const value = pick(point);
      if (value === null) { previous = null; continue; }
      // A missing window (offline, opted out) breaks the line instead of bridging it.
      const contiguous = previous !== null && point.start - previous <= windowMs;
      d += `${contiguous ? 'L' : 'M'}${x(point.start).toFixed(1)} ${y(value).toFixed(1)} `;
      previous = point.start;
    }
    return d.trim();
  };
  return <svg className="home-recall-sparkline" viewBox={`0 0 ${width} ${height}`} preserveAspectRatio="none" role="img" aria-label={label} data-debug-id="home-recall-sparkline">
    <line x1={pad} x2={width - pad} y1={height - pad} y2={height - pad} className="home-recall-axis" />
    <path d={path((point) => point.p50)} className="home-recall-line-p50" vectorEffect="non-scaling-stroke" />
    <path d={path((point) => point.p95)} className="home-recall-line-p95" vectorEffect="non-scaling-stroke" />
    {points.length === 1 && <circle cx={x(points[0].start)} cy={y(points[0].p95!)} r="3" className="home-recall-dot" />}
  </svg>;
}

function RecallBody({ bridge, windowMs, now }: { bridge: RecallBridge; windowMs: number; now: number }) {
  if (!bridge.enabled) return <div className="home-widget-state" data-debug-id="home-recall-opted-out">
    <Text role="title">Telemetry is off for this bridge</Text>
    <Text role="body-sm" tone="muted">Recall health needs opt-in telemetry: counts, timings and sizes only, sent once every 30 minutes. No queries or memory text leave the bridge.</Text>
    <Link href={recallSettingsHref(bridge.id)} data-debug-id="home-recall-settings-link">Open bridge settings for {bridge.label}</Link>
  </div>;
  const latest = bridge.latest;
  if (!latest || bridge.updatedAt === null) return <div className="home-widget-state" data-debug-id="home-recall-waiting">
    <Text role="title">Waiting for the first 30-minute window</Text>
    <Text role="body-sm" tone="muted">Telemetry is on. The bridge sends its first batch a few minutes after the next half hour.</Text>
  </div>;
  const status = latest.status ? STATUS[latest.status] : { label: 'No worker data', tone: 'neutral' as Tone };
  const total = latest.queries + latest.searches;
  const p95s = bridge.series.map((point) => point.p95).filter((value): value is number => value !== null);
  return <>
    <div className="home-recall-summary">
      <StatusPill tone={status.tone} data-debug-id="home-recall-status">{status.label}</StatusPill>
      <Text role="caption" tone="muted" data-debug-id="home-recall-updated">{updatedLabel(bridge.updatedAt, now)}, 30-minute windows</Text>
    </div>
    <div className="home-recall-stats">
      <WidgetStat label="Recall p50 / p95" value={latest.p50 === null ? 'No queries' : `${formatMs(latest.p50)} / ${formatMs(latest.p95)}`}
        detail={`${latest.queries.toLocaleString('en-GB')} recall, ${latest.searches.toLocaleString('en-GB')} search queries`} />
      <WidgetStat label="Semantic share" value={latest.semanticShare === null ? 'No queries' : `${Math.round(latest.semanticShare * 100)}%`}
        detail={total ? `of ${total.toLocaleString('en-GB')} queries used vectors` : 'in the last window'} />
      <WidgetStat label="Hints" value={`${latest.hintsFired.toLocaleString('en-GB')} fired`} detail={`${latest.hintsCited.toLocaleString('en-GB')} cited`} />
      <WidgetStat label="Index" value={latest.docs === null ? 'No index' : `${latest.docs.toLocaleString('en-GB')} docs`}
        detail={latest.vectors === null ? 'No vectors' : `${latest.vectors.toLocaleString('en-GB')} vectors`} />
      <WidgetStat label="Worker memory" value={formatBytes(latest.workerBytes)} detail="embedding worker" />
    </div>
    <div className="home-recall-trend">
      {p95s.length ? <RecallSparkline series={bridge.series} windowMs={windowMs}
        label={`Recall latency over the last 24 hours: p95 from ${formatMs(Math.min(...p95s))} to ${formatMs(Math.max(...p95s))} across ${p95s.length} windows.`} />
        : <Text role="caption" tone="muted">No recall queries in the last 24 hours</Text>}
    </div>
    <footer className="home-widget-footer"><Legend items={[{ label: 'p95', tone: 'info' }, { label: 'p50', tone: 'text-faint' }]} /><Text role="caption" tone="muted">{p95s.length ? `Last 24 hours, p95 ${formatMs(Math.min(...p95s))} to ${formatMs(Math.max(...p95s))}` : 'Last 24 hours'}</Text></footer>
  </>;
}

export interface RecallWidgetProps {
  resource?: WidgetResource<RecallData>;
  /** Clock for "Updated …" (fixtures pin it for stable screenshots). */
  now?: number;
}
export function RecallWidget({ resource: supplied, now = Date.now() }: RecallWidgetProps = {}) {
  const query = useGetHomeRecallQuery(undefined, { skip: Boolean(supplied), pollingInterval: RECALL_POLL_MS });
  const resource: WidgetResource<RecallData> = supplied || (query.isError ? { status: 'error', message: 'Unable to load recall health' }
    : query.currentData ? { status: 'ready', data: query.currentData } : { status: 'loading' });
  const data = resource.status === 'ready' ? resource.data : undefined;
  const [picked, setPicked] = useState<string | null>(null);
  // Default to the first bridge that reports telemetry; keep a valid explicit choice.
  const selected = data?.bridges.find((bridge) => bridge.id === picked) || data?.bridges.find((bridge) => bridge.enabled) || data?.bridges[0];
  // The dashboard is only useful once the bridge has sent a window.
  const grafana = data?.grafanaUrl && selected?.enabled && selected.updatedAt !== null ? `${data.grafanaUrl}?var-bridge=${encodeURIComponent(selected.id)}` : '';
  return <section data-debug-id="home-widget-recall" className="home-recall" aria-labelledby="home-recall-title">
    <WidgetHeading id="home-recall-title" title="Recall health">
      {data && data.bridges.length > 1 && <HomeSelect value={selected!.id} onChange={setPicked} aria-label="Bridge" data-debug-id="home-recall-bridge" className="home-recall-bridge-select"
        options={data.bridges.map((bridge) => ({ value: bridge.id, label: bridge.enabled ? bridge.label : `${bridge.label} (telemetry off)` }))} />}
      {data && data.bridges.length === 1 && <Text role="code-sm" tone="muted">{selected!.label}</Text>}
      {grafana && <Link href={grafana} target="_blank" rel="noopener noreferrer" data-debug-id="home-recall-grafana">Open in Grafana</Link>}
    </WidgetHeading>
    <div className="home-card">
      {resource.status !== 'ready' ? <WidgetState status={resource.status} name="Recall health" message={resource.status === 'error' ? resource.message : undefined} onRetry={supplied ? undefined : () => { void query.refetch(); }} />
        : !selected ? <div className="home-widget-state"><Text role="body-sm" tone="muted">No bridges yet</Text><Link data-debug-id="home-recall-add-bridge" href="#/settings/bridges">Add bridge</Link></div>
          : <RecallBody bridge={selected} windowMs={data!.windowMs} now={now} />}
    </div>
  </section>;
}
export default RecallWidget;
