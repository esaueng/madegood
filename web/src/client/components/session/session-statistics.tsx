import type { ReactNode } from "react";
import { Button } from "@/components/ui/button";
import { Segmented } from "@/components/ui/segmented";
import { SportGlyph } from "@/components/ui/sport-badge";
import type { Units } from "@/lib/domain";
import {
  distanceUnit,
  formatDistance,
  formatDurationWords,
  formatSpeed,
  SPORT_NAMES,
  speedUnit,
  toDistance,
  toSpeed,
} from "@/lib/format";
import {
  bucketSessions,
  filterSessions,
  hasFilters,
  type ListSession,
  type Period,
  type PeriodBucket,
  type SessionFilters,
  type StatsTotals,
} from "@/lib/session-stats";
import { BarChart } from "./bar-chart";
import { LoadError, recentLabel, type SessionsState } from "./session-history";

// The Statistics view of /sessions (routes/sessions.statistics.tsx does the fetching).

const PERIODS = { week: "Week", month: "Month", year: "Year" } as const;

/** Reads `?period=`: month unless week or year. */
export const parsePeriod = (value: unknown): Period =>
  value === "week" || value === "year" ? value : "month";

/**
 * Statistics: distance, moving time and fastest 10 s per week, month or year, and the totals
 * by sport. The API has no per-period totals yet, so the bars come from the loaded sessions
 * (labelled as such); the by-sport table is the account's totals from GET /me/stats.
 */
export function SessionStatisticsView({
  period,
  onPeriodChange,
  ...state
}: SessionsState & { period: Period; onPeriodChange: (period: Period) => void }) {
  const { sessions, stats, units, filters } = state;
  if (state.error) return <LoadError retrying={state.retrying} onRetry={state.onRetry} />;
  if (sessions === undefined) {
    return <p className="mt-10 text-muted-foreground">Loading sessions…</p>;
  }
  if (sessions.length === 0) {
    return (
      <p className="mt-8 rounded-card border border-dashed p-8 text-center text-muted-foreground">
        No sessions yet. Statistics appear once you sync your first session.
      </p>
    );
  }
  return (
    <div className="mt-6 grid grid-cols-[minmax(0,1fr)] gap-6">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <Segmented
          label="Period"
          value={period}
          options={Object.entries(PERIODS).map(([value, label]) => ({
            value: value as Period,
            label,
          }))}
          onChange={onPeriodChange}
        />
        <Source
          count={sessions.length}
          filters={filters}
          more={
            state.hasMore ? (
              <Button
                variant="secondary"
                size="sm"
                onClick={state.onLoadMore}
                disabled={state.loadingMore}
              >
                {state.loadingMore ? "Loading…" : "Include 20 more"}
              </Button>
            ) : null
          }
        />
      </div>
      <PeriodCharts sessions={sessions} filters={filters} period={period} units={units} />
      {stats && stats.sessions > 0 && <BySport stats={stats} units={units} />}
    </div>
  );
}

function Source({
  count,
  filters,
  more,
}: {
  count: number;
  filters: SessionFilters;
  more: ReactNode;
}) {
  return (
    <div className="flex flex-wrap items-center gap-3 text-sm text-muted-foreground">
      <p>
        {recentLabel(count)}
        {hasFilters(filters) ? ", filtered" : ""}
      </p>
      {more}
    </div>
  );
}

function bucketName(bucket: PeriodBucket, period: Period) {
  if (period === "year") return String(bucket.start.getFullYear());
  if (period === "month") {
    return bucket.start.toLocaleDateString(undefined, { month: "long", year: "numeric" });
  }
  return `Week of ${bucket.start.toLocaleDateString(undefined, { dateStyle: "medium" })}`;
}

function bucketTick(bucket: PeriodBucket, period: Period) {
  if (period === "year") return String(bucket.start.getFullYear());
  if (period === "month") return bucket.start.toLocaleDateString(undefined, { month: "narrow" });
  return bucket.start.toLocaleDateString(undefined, { month: "numeric", day: "numeric" });
}

export function PeriodCharts({
  sessions,
  filters,
  period,
  units,
  now = new Date(),
}: {
  sessions: ListSession[];
  filters: SessionFilters;
  period: Period;
  units: Units;
  now?: Date;
}) {
  const buckets = bucketSessions(filterSessions(sessions, filters, now), period, now);
  const bars = (value: (b: PeriodBucket) => number | null) =>
    buckets.map((b) => ({
      key: b.start.toISOString(),
      tick: bucketTick(b, period),
      name: bucketName(b, period),
      value: value(b),
    }));
  const totalDistance = buckets.reduce((sum, b) => sum + b.distanceM, 0);
  const bestDistance = Math.max(...buckets.map((b) => b.distanceM));
  const totalMoving = buckets.reduce((sum, b) => sum + b.movingS, 0);
  const bestMoving = Math.max(...buckets.map((b) => b.movingS));
  const speeds = buckets.flatMap((b) => (b.maxSpeed10sMps === null ? [] : [b.maxSpeed10sMps]));
  const fastest = speeds.length > 0 ? Math.max(...speeds) : null;
  const card = "rounded-card border bg-card p-5 shadow-card sm:p-6";
  return (
    <div className="grid grid-cols-[minmax(0,1fr)] gap-5 lg:grid-cols-3">
      <section aria-label="Distance" className={card}>
        <BarChart
          title="Distance"
          metric="distance"
          unit={distanceUnit(units)}
          bars={bars((b) => toDistance(b.distanceM, units))}
          format={(v) => `${Number(v.toFixed(1))} ${distanceUnit(units)}`}
          summary={`Total ${formatDistance(totalDistance, units)} · best ${formatDistance(bestDistance, units)}`}
        />
      </section>
      <section aria-label="Moving time" className={card}>
        <BarChart
          title="Moving time"
          metric="time"
          unit="h"
          bars={bars((b) => b.movingS / 3600)}
          format={(v) => formatDurationWords(v * 3600)}
          summary={`Total ${formatDurationWords(totalMoving)} · best ${formatDurationWords(bestMoving)}`}
        />
      </section>
      <section aria-label="Fastest 10 s" className={card}>
        <BarChart
          title="Fastest 10 s"
          metric="speed"
          unit={speedUnit(units)}
          bars={bars((b) => (b.maxSpeed10sMps === null ? null : toSpeed(b.maxSpeed10sMps, units)))}
          format={(v) => `${v.toFixed(1)} ${speedUnit(units)}`}
          unknown="No 10 s speed"
          summary={fastest === null ? "No 10 s speeds yet" : `Best ${formatSpeed(fastest, units)}`}
        />
      </section>
    </div>
  );
}

export function BySport({ stats, units }: { stats: StatsTotals; units: Units }) {
  const rows = [...stats.bySport].sort((a, b) => b.sessions - a.sessions);
  return (
    <section aria-labelledby="by-sport" className="rounded-card border bg-card shadow-card">
      <div className="flex flex-wrap items-baseline justify-between gap-2 px-5 pt-5 sm:px-6">
        <h2 id="by-sport" className="text-[22px] font-bold">
          By sport
        </h2>
        <p className="text-sm text-muted-foreground">All your sessions</p>
      </div>
      <div className="overflow-x-auto px-1 pb-3 sm:px-3">
        <table className="mt-2 w-full text-left text-sm tabular-nums">
          <thead className="text-muted-foreground">
            <tr className="border-b">
              <th scope="col" className="px-2 py-2.5 sm:px-3 font-semibold">
                Sport
              </th>
              <th scope="col" className="px-2 py-2.5 sm:px-3 text-right font-semibold">
                Sessions
              </th>
              <th
                scope="col"
                className="px-2 py-2.5 sm:px-3 text-right font-semibold text-metric-distance"
              >
                Distance
              </th>
              <th
                scope="col"
                className="px-2 py-2.5 sm:px-3 text-right font-semibold text-metric-time"
              >
                Moving time
              </th>
            </tr>
          </thead>
          <tbody>
            {rows.map((row) => (
              <tr key={row.sport} className="border-b last:border-b-0">
                <th scope="row" className="px-2 py-3 sm:px-3 font-semibold">
                  <span className="inline-flex items-center gap-2">
                    <span className="text-primary max-sm:hidden">
                      <SportGlyph sport={row.sport} size={18} />
                    </span>
                    {SPORT_NAMES[row.sport]}
                  </span>
                </th>
                <td className="px-2 py-3 sm:px-3 text-right">{row.sessions}</td>
                <td className="px-2 py-3 sm:px-3 text-right whitespace-nowrap">
                  {formatDistance(row.distanceM, units)}
                </td>
                <td className="px-2 py-3 sm:px-3 text-right whitespace-nowrap">
                  {formatDurationWords(row.movingS)}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}
