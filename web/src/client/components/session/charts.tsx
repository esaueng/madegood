import { useMemo } from "react";
import {
  Area,
  CartesianGrid,
  ComposedChart,
  Dot,
  Line,
  ReferenceDot,
  ReferenceLine,
  ResponsiveContainer,
  Tooltip,
  XAxis,
  YAxis,
} from "recharts";
import type { Units } from "@/lib/api";
import {
  CHART_BLOCK_HEIGHT,
  CHART_PLOT_HEIGHT,
  chartsFor,
  fraction,
  heartRateRange,
  maneuverTimes,
  speedDomain,
  tickLabel,
  timeTicks,
  valueTicks,
} from "@/lib/chart-scale";
import { formatDuration, speedUnit, toSpeed } from "@/lib/format";
import { speedSeries, type Track, thin } from "@/lib/track";
import { cn } from "@/lib/utils";

const MAX_POINTS = 800;

type Point = { t: number; value: number | null };

function SeriesChart({
  title,
  unit,
  description,
  data,
  domain,
  metric,
  cursorT,
  cursorValue,
  onSeek,
  endT,
  area = false,
  marks = [],
}: {
  title: string;
  unit: string;
  /** The chart's accessible description (it is an image to screen readers). */
  description: string;
  data: Point[];
  domain: [number, number];
  metric: "speed" | "heart";
  cursorT: number;
  cursorValue: number | null;
  onSeek: (t: number) => void;
  endT: number;
  /** Fill under the line and mark isolated points (speed, which has gaps). */
  area?: boolean;
  /** Times of tick marks along the bottom edge (tacks and gybes). */
  marks?: number[];
}) {
  const color = `var(--metric-${metric})`;
  const yTicks = useMemo(() => valueTicks(domain[0], domain[1]), [domain]);
  const time = useMemo(() => timeTicks(endT), [endT]);
  const isolatedDot = ({ cx, cy, index }: { cx?: number; cy?: number; index?: number }) => {
    const i = index ?? -1;
    return data[i]?.value != null && data[i - 1]?.value == null && data[i + 1]?.value == null ? (
      <Dot key={i} cx={cx} cy={cy} r={2.5} fill={color} />
    ) : null;
  };
  return (
    <figure className="m-0" style={{ height: CHART_BLOCK_HEIGHT }}>
      <figcaption
        className={cn(
          "text-sm font-semibold",
          metric === "speed" ? "text-metric-speed" : "text-metric-heart",
        )}
      >
        {title} ({unit})
      </figcaption>
      {/* Labels sit in HTML around the plot (right and below), so they never scale down. */}
      <div className="relative mt-2 mr-[38px]" style={{ height: CHART_PLOT_HEIGHT }}>
        <div className="absolute inset-0" role="img" aria-label={description}>
          <ResponsiveContainer width="100%" height="100%">
            <ComposedChart
              data={data}
              margin={{ top: 0, right: 0, bottom: 0, left: 0 }}
              style={{ overflow: "visible" }}
              onClick={(state) => {
                const t = Number(state?.activeLabel);
                if (Number.isFinite(t)) onSeek(t);
              }}
            >
              <CartesianGrid stroke="var(--grid)" vertical={false} horizontalValues={yTicks} />
              <XAxis dataKey="t" type="number" domain={[0, endT]} niceTicks="none" hide />
              <YAxis type="number" domain={domain} niceTicks="none" allowDataOverflow hide />
              <Tooltip
                contentStyle={{
                  background: "var(--card)",
                  border: "1px solid var(--border)",
                  borderRadius: 10,
                  fontSize: 12,
                }}
                labelStyle={{ color: "var(--muted-foreground)" }}
                labelFormatter={(t) => formatDuration(Number(t))}
                formatter={(value) => [`${Number(value).toFixed(1)} ${unit}`, title]}
              />
              {area ? (
                <Area
                  type="linear"
                  dataKey="value"
                  stroke={color}
                  strokeWidth={1.75}
                  fill={color}
                  fillOpacity={0.12}
                  dot={isolatedDot}
                  activeDot={{ r: 3 }}
                  isAnimationActive={false}
                  connectNulls={false}
                />
              ) : (
                <Line
                  type="monotone"
                  dataKey="value"
                  stroke={color}
                  strokeWidth={1.75}
                  dot={false}
                  isAnimationActive={false}
                  connectNulls={false}
                />
              )}
              <ReferenceLine x={cursorT} stroke="var(--foreground)" strokeOpacity={0.7} />
              {cursorValue !== null && (
                <ReferenceDot
                  x={cursorT}
                  y={Math.min(domain[1], Math.max(domain[0], cursorValue))}
                  r={4}
                  fill={color}
                  stroke="var(--card)"
                  strokeWidth={2}
                />
              )}
            </ComposedChart>
          </ResponsiveContainer>
        </div>
        <ChartMarks marks={marks} endT={endT} />
        <div aria-hidden className="pointer-events-none text-xs text-muted-foreground tabular-nums">
          {yTicks.map((v) => (
            <span
              key={v}
              className="absolute -right-[38px] -translate-y-1/2"
              style={{ top: `${(1 - fraction(v, domain[0], domain[1])) * 100}%` }}
            >
              {tickLabel(v, yTicks)}
            </span>
          ))}
          {time.ticks.map((tick) => (
            <span
              key={tick.t}
              className="absolute top-[calc(100%+6px)] -translate-x-1/2"
              style={{ left: `${fraction(tick.t, 0, endT) * 100}%` }}
            >
              {tick.label}
            </span>
          ))}
          <span className="absolute top-[calc(100%+6px)] -right-[38px]">{time.unit}</span>
        </div>
      </div>
    </figure>
  );
}

/** Short ticks along the plot's bottom edge, one per tack or gybe. */
export function ChartMarks({ marks, endT }: { marks: number[]; endT: number }) {
  if (marks.length === 0 || !(endT > 0)) return null;
  return (
    <div aria-hidden className="pointer-events-none absolute inset-x-0 bottom-0 h-2">
      {marks.map((t, i) => (
        <span
          // biome-ignore lint/suspicious/noArrayIndexKey: marks never reorder.
          key={i}
          data-mark=""
          className="absolute bottom-0 h-2 w-px bg-foreground/55"
          style={{ left: `${fraction(t, 0, endT) * 100}%` }}
        />
      ))}
    </div>
  );
}

export default function SessionCharts({
  track,
  units,
  cursorT,
  cursorSpeed,
  cursorHeartRate,
  onSeek,
}: {
  track: Track;
  units: Units;
  cursorT: number;
  /** m/s at the cursor, or null. */
  cursorSpeed: number | null;
  cursorHeartRate: number | null;
  onSeek: (t: number) => void;
}) {
  const speed = useMemo(
    () =>
      speedSeries(track, MAX_POINTS).map(({ t, value }) => ({
        t,
        value: value === null ? null : toSpeed(value, units),
      })),
    [track, units],
  );
  const speedRange = useMemo(() => speedDomain(speed.map((p) => p.value)), [speed]);
  const marks = useMemo(() => maneuverTimes(track), [track]);
  const hr = useMemo(
    () => thin(track.hr, MAX_POINTS).map((h) => ({ t: h.t, value: h.bpm })),
    [track],
  );
  const hrRange = useMemo(() => heartRateRange(hr.map((p) => p.value)), [hr]);
  const unit = speedUnit(units);
  const shown = useMemo(() => chartsFor(track), [track]);
  return (
    <div className="grid gap-4">
      {shown.speed && speed.length > 0 && (
        <SeriesChart
          title="Speed"
          unit={unit}
          description={`Speed over time, in ${unit}.${marks.length > 0 ? " Ticks along the bottom mark tacks and gybes." : ""}`}
          area
          data={speed}
          domain={speedRange}
          metric="speed"
          marks={marks}
          cursorT={cursorT}
          cursorValue={cursorSpeed === null ? null : toSpeed(cursorSpeed, units)}
          onSeek={onSeek}
          endT={track.endT}
        />
      )}
      {shown.heartRate && hrRange && (
        <SeriesChart
          title="Heart rate"
          unit="bpm"
          description="Heart rate over time, in beats per minute."
          data={hr}
          domain={hrRange}
          metric="heart"
          cursorT={cursorT}
          cursorValue={cursorHeartRate}
          onSeek={onSeek}
          endT={track.endT}
        />
      )}
    </div>
  );
}
