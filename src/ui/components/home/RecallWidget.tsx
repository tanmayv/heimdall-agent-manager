import { useState } from 'react';
import { Link, StatusPill, Text, type Tone } from '@ui';
import { useGetHomeRecallQuery } from '../../api/endpoints/home';
import { buildRouteHash } from '../../utils/appLocation';
import { HomeSelect } from './HomeSelect';
import { RECALL_DAYS, type RecallBridge, type RecallData, type RecallDay, type RecallPoint, type RecallStatus, type WidgetResource } from './widgetData';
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

interface DailyPart { label: string; pick: (day: RecallDay) => number }
interface DailySegment { key: string; label: string; tone: string; pick: (day: RecallDay) => number; parts?: DailyPart[] }
const NOT_SENT_PARTS: DailyPart[] = [
  { label: 'fenced', pick: (day) => day.messages.fenced },
  { label: 'too late', pick: (day) => day.messages.late },
  { label: 'delivery failed', pick: (day) => day.messages.failed },
];
const MESSAGE_SEGMENTS: DailySegment[] = [
  { key: 'fresh', label: 'New hint', tone: 'success', pick: (day) => day.messages.fresh },
  { key: 'sent', label: 'Already sent', tone: 'info', pick: (day) => day.messages.sent },
  { key: 'unsent', label: 'Found but not sent', tone: 'warning', parts: NOT_SENT_PARTS,
    pick: (day) => NOT_SENT_PARTS.reduce((sum, part) => sum + part.pick(day), 0) },
  { key: 'none', label: 'No hint', tone: 'text-faint', pick: (day) => day.messages.none },
];
const TASK_SEGMENTS: DailySegment[] = [
  { key: 'attached', label: 'Prior work attached', tone: 'success', pick: (day) => day.tasks.attached },
  { key: 'empty', label: 'Nothing relevant', tone: 'text-faint', pick: (day) => day.tasks.empty },
  { key: 'unavailable', label: 'Not loaded', tone: 'warning', pick: (day) => day.tasks.unavailable },
];
const dayLabel = (day: number) => new Date(day).toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short', timeZone: 'UTC' });

/** One stacked bar per UTC day, oldest left; hover a bar for its counts. */
export function RecallDailyBars({ id, title, unit, days, segments }: { id: string; title: string; unit: string; days: RecallDay[]; segments: DailySegment[] }) {
  const [hovered, setHovered] = useState<number | null>(null);
  const totals = days.map((day) => segments.reduce((sum, segment) => sum + segment.pick(day), 0));
  const top = Math.max(...totals, 0);
  const describe = (day: RecallDay, total: number) => `${dayLabel(day.day)}: ${total.toLocaleString('en-GB')} ${unit}${total ? ` (${segments.map((segment) => `${segment.pick(day).toLocaleString('en-GB')} ${segment.label.toLowerCase()}`).join(', ')})` : ''}`;
  /** Why a segment's items happened, e.g. "Found but not sent: 1 fenced, 2 too late". Empty when none did. */
  const reasons = (day: RecallDay) => segments.filter((segment) => segment.parts && segment.pick(day) > 0)
    .map((segment) => `${segment.label}: ${segment.parts!.filter((part) => part.pick(day) > 0).map((part) => `${part.pick(day).toLocaleString('en-GB')} ${part.label}`).join(', ')}`).join('. ');
  const full = (day: RecallDay, total: number) => [describe(day, total), reasons(day)].filter(Boolean).join('. ');
  const shown = hovered ?? days.length - 1;
  const width = 280, height = 72, gap = 6, bar = (width - gap * (days.length - 1)) / Math.max(days.length, 1);
  return <div className="home-recall-daily" data-debug-id={`home-recall-${id}`}>
    <Text role="label">{title}</Text>
    {top === 0 ? <Text role="caption" tone="muted" data-debug-id={`home-recall-${id}-empty`}>No {unit} in the last {RECALL_DAYS} days</Text> : <>
      <svg className="home-recall-bars" viewBox={`0 0 ${width} ${height}`} preserveAspectRatio="none" role="img"
        aria-label={`${title}, last ${RECALL_DAYS} days: ${days.map((day, i) => full(day, totals[i])).join('; ')}.`} onMouseLeave={() => setHovered(null)}>
        {days.map((day, i) => {
          let y = height;
          return <g key={day.day} onMouseEnter={() => setHovered(i)} data-debug-id={`home-recall-${id}-day`}>
            <rect x={i * (bar + gap)} y={0} width={bar} height={height} className="home-recall-bar-hit" />
            {segments.map((segment) => {
              const value = segment.pick(day);
              if (!value) return null;
              const h = height * value / top;
              y -= h;
              return <rect key={segment.key} x={i * (bar + gap)} y={y} width={bar} height={h} style={{ fill: `var(--color-${segment.tone})` }} />;
            })}
            <title>{full(day, totals[i])}</title>
          </g>;
        })}
      </svg>
      <Text role="caption" tone="muted" aria-live="polite" data-debug-id={`home-recall-${id}-detail`}>{days[shown] ? describe(days[shown], totals[shown]) : ''}</Text>
      {days[shown] && reasons(days[shown]) && <Text role="caption" tone="muted" data-debug-id={`home-recall-${id}-reasons`}>{reasons(days[shown])}</Text>}
    </>}
    <Legend items={segments.map(({ label, tone }) => ({ label, tone }))} />
  </div>;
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
  const p95s = bridge.series.map((point) => point.p95).filter((value): value is number => value !== null);
  return <>
    <div className="home-recall-summary">
      <StatusPill tone={status.tone} data-debug-id="home-recall-status">{status.label}</StatusPill>
      <Text role="caption" tone="muted" data-debug-id="home-recall-updated">{updatedLabel(bridge.updatedAt, now)}, 30-minute windows</Text>
    </div>
    <div className="home-recall-stats">
      <WidgetStat label="Recall p50 / p95" value={latest.p50 === null ? 'No queries' : `${formatMs(latest.p50)} / ${formatMs(latest.p95)}`}
        detail={`${latest.queries.toLocaleString('en-GB')} recall, ${latest.searches.toLocaleString('en-GB')} search queries`} />
      {/* Hint outcomes per day are in the Messages chart; citations stay as the last window's figure. */}
      <WidgetStat label="Hints cited" value={latest.hintsCited.toLocaleString('en-GB')} detail="hint-shown items cited, last window" />
      <WidgetStat label="Index" value={latest.docs === null ? 'No index' : `${latest.docs.toLocaleString('en-GB')} docs`}
        detail={latest.vectors === null ? 'No vectors' : `${latest.vectors.toLocaleString('en-GB')} vectors`} />
      <WidgetStat label="Worker memory" value={formatBytes(latest.workerBytes)} detail="embedding worker" />
    </div>
    <div className="home-recall-dailies">
      <RecallDailyBars id="messages" title="Messages" unit="messages" days={bridge.days} segments={MESSAGE_SEGMENTS} />
      <RecallDailyBars id="tasks" title="Tasks" unit="task leases" days={bridge.days} segments={TASK_SEGMENTS} />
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
