// Grouping, filtering and per-period totals for the session list and Statistics. The API has
// no per-period buckets or list filters yet (GET /me/stats has totals and bySport only), so
// these run over the sessions the page has loaded, and the pages say so. Dates are bucketed in
// the browser's time zone. Values stay SI (m, s, m/s).

import type { Sport } from "./domain";
import { SPORT_NAMES } from "./format";
import type { RoutePreview } from "./route-preview";

/** The fields these helpers read from a list item. */
export type SessionLike = {
  sport: Sport;
  startedAt: string;
  distanceM: number | null;
  movingS: number | null;
  summary: Record<string, unknown> | null;
};

/**
 * A session list item as the list and Statistics views read it: a subset of lib/api's
 * `Session`, declared here so the views (and their tests) don't depend on the browser API
 * client.
 */
export type ListSession = SessionLike & {
  id: string;
  title: string | null;
  durationS: number | null;
  avgSpeedMps: number | null;
  visibility: "private" | "unlisted" | "public";
  bounds: { south: number; west: number; north: number; east: number } | null;
  preview?: RoutePreview | null;
};

type Totals = { sessions: number; distanceM: number; movingS: number; durationS: number };
/** GET /me/stats, as lib/api's `MeStats`. */
export type StatsTotals = Totals & { bySport: (Totals & { sport: Sport })[] };

const finite = (value: unknown): value is number =>
  typeof value === "number" && Number.isFinite(value);

/** The session's best 10 s mean speed (summary `maxSpeed10s`, docs/metrics.md), or null. */
export const maxSpeed10s = (session: Pick<SessionLike, "summary">): number | null => {
  const value = session.summary?.maxSpeed10s;
  return finite(value) && value >= 0 ? value : null;
};

export const DATE_RANGES = {
  all: "All dates",
  "30d": "Last 30 days",
  "90d": "Last 90 days",
  "12m": "Last 12 months",
  year: "This year",
} as const;

export type DateRange = keyof typeof DATE_RANGES;

export type SessionFilters = { sport?: Sport; dates?: DateRange };

/**
 * The earliest start a date range keeps (local midnight), or null for all dates. As in the
 * app, "Last 30 days" is today and the 29 days before it, and "Last 90 days" today and the
 * 89 before. "Last 12 months" starts on this date a year ago, or on the last day of that
 * month when it is shorter (Feb 29 goes back to Feb 28, never forward to Mar 1).
 */
export function rangeStart(range: DateRange | undefined, now: Date): Date | null {
  const [y, m, d] = [now.getFullYear(), now.getMonth(), now.getDate()];
  switch (range) {
    case "30d":
      return new Date(y, m, d - 29);
    case "90d":
      return new Date(y, m, d - 89);
    case "12m": {
      const lastDay = new Date(y - 1, m + 1, 0).getDate();
      return new Date(y - 1, m, Math.min(d, lastDay));
    }
    case "year":
      return new Date(y, 0, 1);
    default:
      return null;
  }
}

export function filterSessions<T extends SessionLike>(
  sessions: readonly T[],
  filters: SessionFilters,
  now: Date,
): T[] {
  const from = rangeStart(filters.dates, now)?.getTime() ?? null;
  return sessions.filter(
    (s) =>
      (!filters.sport || s.sport === filters.sport) &&
      (from === null || new Date(s.startedAt).getTime() >= from),
  );
}

/**
 * The filters as they live in the address (`?sport=kayak&dates=30d`), shared by History and
 * Statistics. Unknown values are dropped, and "all dates" is the default, so it is left out.
 */
export function validateSessionsSearch(search: Record<string, unknown>): SessionFilters {
  const { sport, dates } = search;
  const filters: SessionFilters = {};
  if (typeof sport === "string" && Object.hasOwn(SPORT_NAMES, sport)) {
    filters.sport = sport as Sport;
  }
  if (typeof dates === "string" && Object.hasOwn(DATE_RANGES, dates) && dates !== "all") {
    filters.dates = dates as DateRange;
  }
  return filters;
}

/**
 * Where sign-in returns to: the same view with its valid filters (and Statistics' period),
 * so signing in doesn't drop them.
 */
export function sessionsReturnPath(statistics: boolean, search: Record<string, unknown>): string {
  const params = new URLSearchParams();
  const { sport, dates } = validateSessionsSearch(search);
  if (sport) params.set("sport", sport);
  if (dates) params.set("dates", dates);
  if (statistics && (search.period === "week" || search.period === "year")) {
    params.set("period", search.period);
  }
  const query = params.toString();
  return `/sessions${statistics ? "/statistics" : ""}${query ? `?${query}` : ""}`;
}

export const hasFilters = (filters: SessionFilters) =>
  Boolean(filters.sport) || (filters.dates !== undefined && filters.dates !== "all");

export type Subtotal = { sessions: number; distanceM: number; movingS: number };

const addTo = (total: Subtotal, s: SessionLike) => {
  total.sessions++;
  total.distanceM += finite(s.distanceM) ? s.distanceM : 0;
  total.movingS += finite(s.movingS) ? s.movingS : 0;
};

export type MonthGroup<T> = {
  /** "2027-06": stable across pages, for keys. */
  key: string;
  /** The first day of the month, local time. */
  start: Date;
  sessions: T[];
  subtotal: Subtotal;
};

const monthKey = (d: Date) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}`;

/**
 * Groups sessions by the month they started in, newest month first, sessions newest first.
 * Months split across loaded pages merge into one group.
 */
export function groupByMonth<T extends SessionLike>(sessions: readonly T[]): MonthGroup<T>[] {
  const groups = new Map<string, MonthGroup<T>>();
  for (const session of sessions) {
    const started = new Date(session.startedAt);
    if (Number.isNaN(started.getTime())) continue;
    const key = monthKey(started);
    let group = groups.get(key);
    if (!group) {
      group = {
        key,
        start: new Date(started.getFullYear(), started.getMonth(), 1),
        sessions: [],
        subtotal: { sessions: 0, distanceM: 0, movingS: 0 },
      };
      groups.set(key, group);
    }
    group.sessions.push(session);
    addTo(group.subtotal, session);
  }
  const newest = (a: SessionLike, b: SessionLike) =>
    new Date(b.startedAt).getTime() - new Date(a.startedAt).getTime();
  return [...groups.values()]
    .sort((a, b) => b.start.getTime() - a.start.getTime())
    .map((group) => ({ ...group, sessions: group.sessions.sort(newest) }));
}

export type Period = "week" | "month" | "year";

export type PeriodBucket = Subtotal & {
  /** Local midnight on the bucket's first day (a Monday for weeks). */
  start: Date;
  /** The best 10 s speed of the bucket's sessions, or null. */
  maxSpeed10sMps: number | null;
};

/** How many weeks and months the charts show, ending with the current one. */
export const PERIOD_BARS = { week: 12, month: 12 } as const;
/** At most this many years, ending with the current one. */
export const MAX_YEAR_BARS = 10;

function periodStart(d: Date, period: Period): Date {
  if (period === "year") return new Date(d.getFullYear(), 0, 1);
  if (period === "month") return new Date(d.getFullYear(), d.getMonth(), 1);
  // Weeks start on Monday, as ISO weeks do.
  const offset = (d.getDay() + 6) % 7;
  return new Date(d.getFullYear(), d.getMonth(), d.getDate() - offset);
}

function shift(start: Date, period: Period, by: number): Date {
  if (period === "year") return new Date(start.getFullYear() + by, 0, 1);
  if (period === "month") return new Date(start.getFullYear(), start.getMonth() + by, 1);
  return new Date(start.getFullYear(), start.getMonth(), start.getDate() + 7 * by);
}

/**
 * Totals per week, month or year, oldest first, ending with the period that holds `now`:
 * 12 weeks, 12 months, or every year back to the oldest session (at least 5, at most 10).
 * Sessions outside those periods are left out. Empty periods are kept, so bars line up.
 */
export function bucketSessions(
  sessions: readonly SessionLike[],
  period: Period,
  now: Date,
): PeriodBucket[] {
  const last = periodStart(now, period);
  let count: number;
  if (period === "year") {
    // A loop, not Math.min(...years): spreading thousands of sessions overflows the stack.
    let oldest = now.getFullYear();
    for (const s of sessions) {
      const year = new Date(s.startedAt).getFullYear();
      if (year < oldest) oldest = year;
    }
    count = Math.min(MAX_YEAR_BARS, Math.max(5, now.getFullYear() - oldest + 1));
  } else {
    count = PERIOD_BARS[period];
  }
  const buckets: PeriodBucket[] = [];
  for (let i = count - 1; i >= 0; i--) {
    buckets.push({
      start: shift(last, period, -i),
      sessions: 0,
      distanceM: 0,
      movingS: 0,
      maxSpeed10sMps: null,
    });
  }
  const first = (buckets[0] as PeriodBucket).start.getTime();
  const end = shift(last, period, 1).getTime();
  for (const session of sessions) {
    const t = new Date(session.startedAt).getTime();
    if (!(t >= first && t < end)) continue;
    const start = periodStart(new Date(t), period).getTime();
    const bucket = buckets.find((b) => b.start.getTime() === start);
    if (!bucket) continue;
    addTo(bucket, session);
    const max = maxSpeed10s(session);
    if (max !== null) bucket.maxSpeed10sMps = Math.max(bucket.maxSpeed10sMps ?? 0, max);
  }
  return buckets;
}
