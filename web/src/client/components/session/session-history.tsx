import { Link } from "@tanstack/react-router";
import type { ReactNode } from "react";
import { Button } from "@/components/ui/button";
import { MetricList, MetricValue } from "@/components/ui/metric-value";
import type { Units } from "@/lib/domain";
import { distanceUnit, formatDistance, formatDurationWords, toDistance } from "@/lib/format";
import {
  bucketSessions,
  filterSessions,
  groupByMonth,
  hasFilters,
  type ListSession,
  type SessionFilters,
  type StatsTotals,
  type Subtotal,
} from "@/lib/session-stats";
import { BarChart } from "./bar-chart";
import { RouteCard } from "./route-card";

// The History view of /sessions. It takes the API's answers as props, so tests render it with
// made-up data; routes/sessions.index.tsx does the fetching.

/** What the History and Statistics views get from the route: data, state and actions. */
export type SessionsState = {
  units: Units;
  stats: StatsTotals | undefined;
  /** Every loaded page's sessions, newest first; undefined while the first page loads. */
  sessions: ListSession[] | undefined;
  filters: SessionFilters;
  error: boolean;
  retrying: boolean;
  onRetry: () => void;
  hasMore: boolean;
  loadingMore: boolean;
  onLoadMore: () => void;
  /** Shown beside a card's title (the visibility icon, once sharing is available). */
  badge?: (session: ListSession) => ReactNode;
};

/** History: the totals card and the loaded sessions as route cards, grouped by month. */
export function SessionHistoryView(state: SessionsState) {
  const { units, stats, sessions, filters } = state;
  if (state.error) return <LoadError retrying={state.retrying} onRetry={state.onRetry} />;
  return (
    <>
      <Totals stats={stats} sessions={sessions ?? []} units={units} filters={filters} />
      {sessions === undefined ? (
        <p className="mt-10 text-muted-foreground">Loading sessions…</p>
      ) : sessions.length === 0 ? (
        <EmptyState />
      ) : (
        <SessionGroups
          sessions={sessions}
          filters={filters}
          units={units}
          badge={state.badge}
          more={
            state.hasMore ? (
              <Button variant="secondary" onClick={state.onLoadMore} disabled={state.loadingMore}>
                {state.loadingMore ? "Loading…" : "Load more"}
              </Button>
            ) : null
          }
        />
      )}
    </>
  );
}

export function LoadError({ retrying, onRetry }: { retrying: boolean; onRetry: () => void }) {
  return (
    <div
      role="alert"
      className="mt-8 flex flex-wrap items-center gap-3 rounded-card border bg-card p-5 shadow-card"
    >
      <p>Could not load your sessions.</p>
      <Button variant="secondary" onClick={onRetry} disabled={retrying}>
        {retrying ? "Trying again…" : "Try again"}
      </Button>
    </div>
  );
}

function EmptyState() {
  return (
    <div className="mt-8 rounded-card border border-dashed p-8 text-center text-muted-foreground">
      <p>No sessions yet. Record one on your Apple Watch or iPhone and turn on sync.</p>
      <p className="mt-2">
        <Link
          to="/support"
          hash="account"
          className="font-semibold text-accent-foreground underline underline-offset-4"
        >
          How syncing works
        </Link>
      </p>
    </div>
  );
}

const monthName = (start: Date) =>
  start.toLocaleDateString(undefined, { month: "long", year: "numeric" });

/**
 * The totals from GET /me/stats (every session, unfiltered) and distance by month for the
 * last 12 months of the loaded sessions. Hidden for an account without sessions, which shows
 * the empty state instead of zeros.
 */
export function Totals({
  stats,
  sessions,
  units,
  filters = {},
}: {
  stats: StatsTotals | undefined;
  sessions: ListSession[];
  units: Units;
  /** Carried to the Statistics link. */
  filters?: SessionFilters;
}) {
  if (!stats) return <div className="mt-6 h-40" />;
  if (stats.sessions === 0) return null;
  const months = bucketSessions(sessions, "month", new Date());
  return (
    <section
      aria-label="Totals"
      className="mt-6 grid overflow-hidden rounded-card border bg-card shadow-card lg:grid-cols-[1.35fr_1fr]"
    >
      <div className="flex flex-col">
        <MetricList className="grid-cols-2 gap-x-6 gap-y-5 p-5 sm:grid-cols-4 sm:p-7">
          <MetricValue
            label="Distance"
            metric="distance"
            value={formatDistance(stats.distanceM, units)}
          />
          <MetricValue
            label="Moving time"
            metric="time"
            value={formatDurationWords(stats.movingS)}
          />
          <MetricValue
            label="Total time"
            metric="time"
            value={formatDurationWords(stats.durationS)}
          />
          <MetricValue label="Sessions" value={String(stats.sessions)} />
        </MetricList>
        <p className="mt-auto border-t px-5 py-4 text-sm text-muted-foreground sm:px-7">
          All sports · all dates
        </p>
      </div>
      {sessions.length > 0 && (
        <div className="border-t bg-muted/40 p-5 sm:px-7 lg:border-t-0 lg:border-l">
          <BarChart
            title="Distance by month"
            metric="distance"
            unit={distanceUnit(units)}
            height={120}
            bars={months.map((m) => ({
              key: m.start.toISOString(),
              tick: m.start.toLocaleDateString(undefined, { month: "narrow" }),
              name: monthName(m.start),
              value: toDistance(m.distanceM, units),
            }))}
            format={(value) => `${Number(value.toFixed(1))} ${distanceUnit(units)}`}
            summary={recentLabel(sessions.length)}
            action={
              <Link
                to="/sessions/statistics"
                search={filters}
                className="text-sm font-semibold text-accent-foreground underline underline-offset-4"
              >
                Statistics
              </Link>
            }
          />
        </div>
      )}
    </section>
  );
}

/** The caption on figures computed from loaded sessions rather than the API's totals. */
export const recentLabel = (count: number) =>
  `From your ${count === 1 ? "most recent session" : `${count} most recent sessions`}`;

export function subtotalText(subtotal: Subtotal, units: Units) {
  return [
    `${subtotal.sessions} ${subtotal.sessions === 1 ? "session" : "sessions"}`,
    formatDistance(subtotal.distanceM, units),
    formatDurationWords(subtotal.movingS),
  ].join(" · ");
}

export function SessionGroups({
  sessions,
  filters,
  units,
  badge,
  more,
  now = new Date(),
}: {
  sessions: ListSession[];
  filters: SessionFilters;
  units: Units;
  badge?: (session: ListSession) => ReactNode;
  more: ReactNode;
  now?: Date;
}) {
  const filtered = filterSessions(sessions, filters, now);
  const groups = groupByMonth(filtered);
  return (
    <section aria-label="Sessions" className="mt-10">
      {hasFilters(filters) && (
        <p className="mb-6 text-sm text-muted-foreground" aria-live="polite">
          Filters apply to the {sessions.length} {sessions.length === 1 ? "session" : "sessions"}{" "}
          loaded so far: {filtered.length} {filtered.length === 1 ? "match" : "matches"}.
          {more ? " Load more to search further back." : ""}
        </p>
      )}
      <div className="grid gap-10">
        {groups.map((group) => (
          <section key={group.key} aria-labelledby={`month-${group.key}`}>
            <div className="mb-4 flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
              <h2 id={`month-${group.key}`} className="text-[22px] font-bold">
                {monthName(group.start)}
              </h2>
              <p className="text-sm text-muted-foreground">{subtotalText(group.subtotal, units)}</p>
            </div>
            <ul className="grid gap-5 sm:grid-cols-2 lg:grid-cols-3">
              {group.sessions.map((session) => (
                <li key={session.id} className="grid">
                  <RouteCard session={session} units={units} badge={badge?.(session)} />
                </li>
              ))}
            </ul>
          </section>
        ))}
      </div>
      {more && <div className="mt-10 text-center">{more}</div>}
    </section>
  );
}
