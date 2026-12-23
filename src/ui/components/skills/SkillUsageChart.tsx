/**
 * Skill usage charts (docs/plans/skills-catalog-and-usage.md §6.2, §6.3; ticket T9).
 * ------------------------------------------------------------------
 * Hand-written SVG, following `RecallDailyBars` (home/RecallWidget.tsx): one bar per
 * UTC day, oldest left; hovering a bar names its day and loads. The list card's
 * sparkline is a single polyline over the same series. Both render statically (no
 * effects), so `tests/ui_skills_usage_test.ts` can render them to markup.
 */
import React from 'react';
import { Text } from '@ui';
import { loadsPhrase, sparklinePoints, usageBars, usageDayLabel, type UsageDay } from './skillUsage';

const BAR_WIDTH = 280;
const BAR_HEIGHT = 72;

export interface SkillUsageChartProps {
  series: readonly UsageDay[];
  /** e.g. "last 30 days", used in the accessible name and the empty line. */
  rangeLabel: string;
}

export function SkillUsageChart({ series, rangeLabel }: SkillUsageChartProps) {
  const [hovered, setHovered] = React.useState<number | null>(null);
  const gap = series.length > 40 ? 1 : series.length > 14 ? 2 : 6;
  const bars = usageBars(series, BAR_WIDTH, BAR_HEIGHT, gap);
  const total = series.reduce((sum, day) => sum + day.loads, 0);
  const shown = hovered ?? series.length - 1;
  const describe = (day: UsageDay) => `${usageDayLabel(day.day)}: ${loadsPhrase(day.loads)}`;

  if (total === 0) {
    return (
      <Text as="div" role="caption" tone="muted" data-debug-id="skill-usage-chart-empty">
        No loads in the {rangeLabel}.
      </Text>
    );
  }
  return (
    <div className="flex flex-col gap-1" data-debug-id="skill-usage-chart">
      <svg
        className="block h-[72px] w-full"
        viewBox={`0 0 ${BAR_WIDTH} ${BAR_HEIGHT}`}
        preserveAspectRatio="none"
        role="img"
        aria-label={`Loads per day, ${rangeLabel}: ${series.map(describe).join('; ')}.`}
        onMouseLeave={() => setHovered(null)}
      >
        {bars.map((bar, i) => (
          <g key={bar.day} onMouseEnter={() => setHovered(i)} data-debug-id="skill-usage-chart-day">
            <rect
              x={bar.x}
              y={0}
              width={bar.width}
              height={BAR_HEIGHT}
              style={{ fill: hovered === i ? 'var(--color-border-subtle)' : 'transparent' }}
            />
            {bar.loads > 0 ? (
              <rect x={bar.x} y={bar.y} width={bar.width} height={bar.height} style={{ fill: 'var(--color-info)' }} data-loads={bar.loads} />
            ) : null}
            <title>{describe(bar)}</title>
          </g>
        ))}
      </svg>
      <Text as="div" role="caption" tone="muted" aria-live="polite" data-debug-id="skill-usage-chart-detail">
        {series[shown] ? describe(series[shown]) : ''}
      </Text>
    </div>
  );
}

export interface SkillSparklineProps {
  values: readonly number[];
  label: string;
  debugId?: string;
}

/** A 30-day sparkline for a list card. Decorative size; the label carries the numbers. */
export function SkillSparkline({ values, label, debugId }: SkillSparklineProps) {
  const width = 72;
  const height = 18;
  const points = sparklinePoints(values, width, height);
  if (!points) return null;
  return (
    <svg
      className="block h-[18px] w-[72px] shrink-0 overflow-visible"
      viewBox={`0 0 ${width} ${height}`}
      preserveAspectRatio="none"
      role="img"
      aria-label={label}
      data-debug-id={debugId}
    >
      <line x1={0} x2={width} y1={height - 1} y2={height - 1} style={{ stroke: 'var(--color-border-subtle)', strokeWidth: 1 }} vectorEffect="non-scaling-stroke" />
      <polyline
        points={points}
        style={{ fill: 'none', stroke: 'var(--color-info)', strokeWidth: 1.5, strokeLinejoin: 'round', strokeLinecap: 'round' }}
        vectorEffect="non-scaling-stroke"
      />
    </svg>
  );
}

export default SkillUsageChart;
