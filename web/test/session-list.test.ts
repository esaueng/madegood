import {
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  Outlet,
  RouterProvider,
  useSearch,
} from "@tanstack/react-router";
import { createElement } from "react";
import { renderToString } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { BarChart, niceMax } from "../src/client/components/session/bar-chart";
import { SPEED_SCALE, SPEED_UNKNOWN_COLOR } from "../src/client/components/session/colors";
import {
  boundsAspect,
  RouteThumb,
  thumbStrokes,
} from "../src/client/components/session/route-thumb";
import {
  LoadError,
  SessionHistoryView,
  type SessionsState,
  Totals,
} from "../src/client/components/session/session-history";
import {
  parsePeriod,
  SessionStatisticsView,
} from "../src/client/components/session/session-statistics";
import { SessionsHead } from "../src/client/components/session/sessions-head";
import type { Units } from "../src/client/lib/domain";
import { durationParts, formatDurationWords, sessionHeading } from "../src/client/lib/format";
import {
  decodePolyline,
  MAX_PREVIEW_POINTS,
  parseRoutePreview,
  previewStrokes,
} from "../src/client/lib/route-preview";
import {
  bucketSessions,
  filterSessions,
  groupByMonth,
  type ListSession,
  maxSpeed10s,
  rangeStart,
  type StatsTotals,
  sessionsReturnPath,
  validateSessionsSearch,
} from "../src/client/lib/session-stats";

// The session list and Statistics (PR 3 of the web overhaul). All data is synthetic: routes
// near 0,0 and dates in 2027. Tests run in workerd, whose time zone is UTC.

/** Google's polyline encoding, precision 5, for building previews. */
function encodePolyline(points: [number, number][]): string {
  let out = "";
  let [prevLat, prevLon] = [0, 0];
  const encode = (value: number) => {
    let v = value < 0 ? ~(value << 1) : value << 1;
    while (v >= 0x20) {
      out += String.fromCharCode((0x20 | (v & 0x1f)) + 63);
      v >>= 5;
    }
    out += String.fromCharCode(v + 63);
  };
  for (const [lat, lon] of points) {
    const [la, lo] = [Math.round(lat * 1e5), Math.round(lon * 1e5)];
    encode(la - prevLat);
    encode(lo - prevLon);
    [prevLat, prevLon] = [la, lo];
  }
  return out;
}

function session(overrides: Partial<ListSession> = {}): ListSession {
  return {
    id: crypto.randomUUID(),
    sport: "sailing",
    title: null,
    visibility: "private",
    startedAt: "2027-06-12T14:20:00Z",
    durationS: 2400,
    movingS: 1920,
    distanceM: 20_000,
    avgSpeedMps: 10.4,
    summary: { maxSpeed10s: 13.5 },
    bounds: { south: 0, west: 0, north: 0.01, east: 0.02 },
    ...overrides,
  };
}

const UTC = { locale: "en-US", timeZone: "UTC" };

describe("session headings", () => {
  it("uses the date as the title of an untitled session, with the sport as the subtitle", () => {
    expect(sessionHeading(session({ sport: "windsurfing" }), UTC)).toEqual({
      title: "Sat, Jun 12, 2027",
      subtitle: "Windsurfing · 2:20 PM",
      untitled: true,
    });
    // A blank title is untitled too.
    expect(sessionHeading(session({ title: "  " }), UTC).title).toBe("Sat, Jun 12, 2027");
  });

  it("keeps a title and moves the date into the subtitle", () => {
    expect(sessionHeading(session({ title: "Evening race" }), UTC)).toEqual({
      title: "Evening race",
      subtitle: "Sailing · Sat, Jun 12, 2027 · 2:20 PM",
      untitled: false,
    });
  });
});

describe("durations", () => {
  it("splits into hours, minutes and seconds", () => {
    expect(durationParts(3 * 3600 + 5 * 60 + 9.6)).toEqual({ hours: 3, minutes: 5, seconds: 10 });
    expect(durationParts(null)).toBeNull();
    expect(durationParts(Number.NaN)).toBeNull();
  });

  it("reads as the app's MetricValue does", () => {
    expect(formatDurationWords(3900)).toBe("1 h 05 min");
    expect(formatDurationWords(2940)).toBe("49 min");
    expect(formatDurationWords(45)).toBe("45 s");
    expect(formatDurationWords(null)).toBe("–");
  });
});

describe("route previews", () => {
  // The example in docs/formats.md (Route preview v1).
  const DOC_EXAMPLE = {
    v: 1,
    polyline: "??gE?gEgEgEoK?oK",
    bins: "0124-",
    breaks: [3],
    speedLowMps: 1.2,
    speedHighMps: 5.9,
  };

  it("decodes the polyline as latitude, then longitude", () => {
    expect(decodePolyline(DOC_EXAMPLE.polyline)).toEqual([
      [0, 0],
      [0.001, 0],
      [0.002, 0.001],
      [0.003, 0.003],
      [0.003, 0.005],
    ]);
    expect(decodePolyline(encodePolyline([[-0.01234, 0.05678]]))).toEqual([[-0.01234, 0.05678]]);
  });

  it("rejects a cut-short or out-of-range polyline", () => {
    expect(decodePolyline("??gE?g")).toBeNull();
    expect(decodePolyline("?? gE")).toBeNull();
    expect(parseRoutePreview({ ...DOC_EXAMPLE, polyline: "??gE?g" })).toBeNull();
  });

  it("colors each stretch by its bin, with unknown speed in gray, and never joins across a break", () => {
    const preview = parseRoutePreview(DOC_EXAMPLE);
    expect(preview?.bins).toEqual([0, 1, 2, 4, null]);
    expect([...(preview?.breaks ?? [])]).toEqual([3]);
    const strokes = previewStrokes(preview as NonNullable<typeof preview>, 360, 130, 16);
    // Points 0–1 (bin 1) and 1–2 (bin 2), nothing from 2 to 3, then 3–4 (unknown).
    expect(strokes.map((s) => s.bin)).toEqual([1, 2, null]);
    expect(strokes.map((s) => s.points.split(" ").length)).toEqual([2, 2, 2]);
    expect(strokes[1]?.points.split(" ")[1]).not.toBe(strokes[2]?.points.split(" ")[0]);
  });

  it("ignores a preview of a version it doesn't know, and junk", () => {
    expect(parseRoutePreview({ ...DOC_EXAMPLE, v: 2 })).toBeNull();
    expect(parseRoutePreview(undefined)).toBeNull();
    expect(parseRoutePreview(null)).toBeNull();
    expect(parseRoutePreview("??gE")).toBeNull();
    expect(parseRoutePreview({ v: 1, polyline: "??" })).toBeNull(); // one point
  });

  // Review of #236: bad bins and breaks were patched over instead of rejected.
  it("rejects bins that don't match the points, and breaks that aren't ascending run starts", () => {
    const valid = { v: 1, polyline: DOC_EXAMPLE.polyline, bins: "0124-", breaks: [3] };
    expect(parseRoutePreview(valid)).not.toBeNull();
    for (const bins of ["012", "0124-0", "0127-", "01x4-", undefined]) {
      expect(parseRoutePreview({ ...valid, bins }), String(bins)).toBeNull();
    }
    for (const breaks of [[0], [5], [3, 2], [2, 2], [1.5], ["3"], undefined]) {
      expect(parseRoutePreview({ ...valid, breaks }), JSON.stringify(breaks)).toBeNull();
    }
  });

  // Review of #236: a 150,000-point preview threw RangeError (Math.min over a spread) while
  // rendering, which took the whole History list down.
  it("rejects a preview over v1's 128 points, and never throws on a huge one", () => {
    const points = (n: number) =>
      Array.from({ length: n }, (_, i) => [(i % 100) * 1e-4, i * 1e-5] as [number, number]);
    const at = (n: number) => ({
      v: 1,
      polyline: encodePolyline(points(n)),
      bins: "2".repeat(n),
      breaks: [],
    });
    expect(parseRoutePreview(at(MAX_PREVIEW_POINTS))?.points).toHaveLength(MAX_PREVIEW_POINTS);
    expect(parseRoutePreview(at(MAX_PREVIEW_POINTS + 1))).toBeNull();
    const huge = at(150_000);
    expect(parseRoutePreview(huge)).toBeNull();
    expect(thumbStrokes(huge)).toEqual([]);
    const html = renderToString(
      createElement(RouteThumb, { session: session({ preview: huge as never }) }),
    );
    expect(html).toContain('data-thumb="bounds"');
  });

  it("falls back to the bounds panel when reading the preview throws", () => {
    const hostile = {
      v: 1,
      get polyline(): string {
        throw new Error("boom");
      },
    };
    expect(thumbStrokes(hostile)).toEqual([]);
    const html = renderToString(
      createElement(RouteThumb, { session: session({ preview: hostile as never }) }),
    );
    expect(html).toContain('data-thumb="bounds"');
  });

  it("projects a long route without spreading it into Math.min", () => {
    const n = 200_000;
    const preview = {
      points: Array.from({ length: n }, (_, i) => [i * 1e-6, i * 1e-6] as [number, number]),
      bins: Array.from({ length: n }, () => 2),
      breaks: new Set<number>(),
    };
    expect(() => previewStrokes(preview, 360, 130, 16)).not.toThrow();
  });

  it("takes longitude the short way across the antimeridian", () => {
    const preview = parseRoutePreview({
      v: 1,
      polyline: encodePolyline([
        [0, 179.998],
        [0.001, 179.999],
        [0.002, -179.999],
        [0.003, -179.998],
      ]),
      bins: "2222",
      breaks: [],
    });
    const strokes = previewStrokes(preview as NonNullable<typeof preview>, 360, 130, 16);
    expect(strokes).toHaveLength(1);
    const xs = (strokes[0]?.points ?? "").split(" ").map((p) => Number(p.split(",")[0]));
    // Steadily eastward, about 0.001° apart, instead of jumping 360° back across the box.
    for (let i = 1; i < xs.length; i++) {
      expect((xs[i] as number) - (xs[i - 1] as number)).toBeGreaterThan(0);
    }
    const steps = xs.slice(1).map((x, i) => x - (xs[i] as number));
    expect(Math.max(...steps) / Math.min(...steps)).toBeLessThan(2.1);
  });

  it("draws the route in the speed colors with the not-for-navigation strip", () => {
    const html = renderToString(
      createElement(RouteThumb, {
        session: session({ preview: DOC_EXAMPLE as ListSession["preview"] }),
      }),
    );
    expect(html).toContain('data-thumb="route"');
    expect(html).toContain(`stroke="${SPEED_SCALE[1]}"`);
    expect(html).toContain(`stroke="${SPEED_UNKNOWN_COLOR}"`);
    expect(html).toContain("Not for navigation");
  });

  it("falls back to a water panel sized to the bounds, with the sport glyph", () => {
    const html = renderToString(
      createElement(RouteThumb, { session: session({ sport: "kayak", preview: undefined }) }),
    );
    expect(html).toContain('data-thumb="bounds"');
    expect(html).toContain('data-bounds-aspect="2.00"');
    expect(html).toContain("Not for navigation");
    expect(html).not.toContain("<polyline");
    // Across the antimeridian, the bounds are narrow, not 360° wide.
    expect(boundsAspect({ south: 0, north: 0.01, west: 179.995, east: -179.995 })).toBeCloseTo(
      1,
      3,
    );
    expect(boundsAspect(null)).toBeNull();
  });
});

describe("month groups", () => {
  it("merges a month split across pages and keeps newest first", () => {
    const page1 = [
      session({ id: "a", startedAt: "2027-06-20T10:00:00Z", distanceM: 1000, movingS: 600 }),
      session({ id: "b", startedAt: "2027-06-05T10:00:00Z", distanceM: 2000, movingS: 1200 }),
    ];
    const page2 = [
      session({ id: "c", startedAt: "2027-06-01T08:00:00Z", distanceM: 500, movingS: null }),
      session({ id: "d", startedAt: "2027-05-30T10:00:00Z", distanceM: null, movingS: 300 }),
    ];
    const groups = groupByMonth([...page1, ...page2]);
    expect(groups.map((g) => g.key)).toEqual(["2027-06", "2027-05"]);
    expect(groups[0]?.sessions.map((s) => s.id)).toEqual(["a", "b", "c"]);
    expect(groups[0]?.subtotal).toEqual({ sessions: 3, distanceM: 3500, movingS: 1800 });
    expect(groups[1]?.subtotal).toEqual({ sessions: 1, distanceM: 0, movingS: 300 });
  });
});

describe("statistics buckets", () => {
  const now = new Date("2027-06-16T12:00:00Z"); // a Wednesday
  const sessions = [
    session({ startedAt: "2027-06-14T09:00:00Z", distanceM: 1000, summary: { maxSpeed10s: 5 } }),
    session({ startedAt: "2027-06-13T09:00:00Z", distanceM: 2000, summary: { maxSpeed10s: 7 } }),
    session({ startedAt: "2027-05-02T09:00:00Z", distanceM: 4000, summary: null }),
    session({ startedAt: "2025-01-02T09:00:00Z", distanceM: 8000, sport: "kayak" }),
  ];

  it("buckets weeks from Monday, ending with this week", () => {
    const weeks = bucketSessions(sessions, "week", now);
    expect(weeks).toHaveLength(12);
    expect(weeks.at(-1)?.start.toISOString()).toBe("2027-06-14T00:00:00.000Z");
    expect(weeks.at(-1)).toMatchObject({ sessions: 1, distanceM: 1000, maxSpeed10sMps: 5 });
    expect(weeks.at(-2)).toMatchObject({ sessions: 1, distanceM: 2000, maxSpeed10sMps: 7 });
  });

  it("buckets the last 12 months and keeps empty ones", () => {
    const months = bucketSessions(sessions, "month", now);
    expect(months).toHaveLength(12);
    expect(months[0]?.start.toISOString()).toBe("2026-07-01T00:00:00.000Z");
    expect(months.at(-1)).toMatchObject({ sessions: 2, distanceM: 3000, maxSpeed10sMps: 7 });
    expect(months.at(-2)).toMatchObject({ sessions: 1, distanceM: 4000, maxSpeed10sMps: null });
    expect(months.at(-3)?.sessions).toBe(0);
  });

  it("buckets years back to the oldest session, at least five", () => {
    const years = bucketSessions(sessions, "year", now);
    expect(years.map((y) => y.start.getFullYear())).toEqual([2023, 2024, 2025, 2026, 2027]);
    expect(years.map((y) => y.sessions)).toEqual([0, 0, 1, 0, 3]);
  });

  it("filters by sport and date range before bucketing", () => {
    expect(filterSessions(sessions, { sport: "kayak" }, now)).toHaveLength(1);
    expect(filterSessions(sessions, { dates: "30d" }, now)).toHaveLength(2);
    expect(filterSessions(sessions, { dates: "year" }, now)).toHaveLength(3);
  });

  // Review of #236: "Last 30 days" kept 31 dates, and a 12-month cutoff on Feb 29 rolled
  // forward to Mar 1.
  it("counts today and the 29 (or 89) days before it, and clamps 12 months back on Feb 29", () => {
    const today = new Date(2027, 5, 16, 12);
    expect(rangeStart("30d", today)).toEqual(new Date(2027, 4, 18));
    expect(rangeStart("90d", today)).toEqual(new Date(2027, 2, 19));
    const at = (iso: string) => session({ startedAt: new Date(iso).toISOString() });
    const edge = [at("2027-05-17T23:59:00"), at("2027-05-18T00:00:00"), at("2027-06-16T08:00:00")];
    expect(filterSessions(edge, { dates: "30d" }, today)).toHaveLength(2);
    expect(rangeStart("12m", new Date(2028, 1, 29, 9))).toEqual(new Date(2027, 1, 28));
    expect(rangeStart("12m", new Date(2027, 2, 31, 9))).toEqual(new Date(2026, 2, 31));
  });

  it("buckets years without spreading every session into Math.min", () => {
    const many = Array.from({ length: 200_000 }, () =>
      session({ startedAt: "2026-03-01T00:00:00Z" }),
    );
    expect(() => bucketSessions(many, "year", now)).not.toThrow();
  });

  it("reads the 10 s best from the summary only, never one fix", () => {
    expect(maxSpeed10s(session({ summary: null }))).toBeNull();
    expect(maxSpeed10s(session({ summary: { maxSpeed: 20 } }))).toBeNull();
    expect(maxSpeed10s(session({ summary: { maxSpeed10s: "fast" } }))).toBeNull();
  });

  // Review of #236: a month without a 10 s speed was announced as "0.0 kn".
  it("reads an unknown bar as unknown, not zero", async () => {
    const html = renderToString(
      createElement(BarChart, {
        title: "Fastest 10 s",
        metric: "speed",
        unit: "kn",
        bars: [
          { key: "a", tick: "M", name: "May 2027", value: null },
          { key: "b", tick: "J", name: "June 2027", value: 0 },
          { key: "c", tick: "J", name: "July 2027", value: 7.84 },
        ],
        format: (v: number) => `${v.toFixed(1)} kn`,
        unknown: "No 10 s speed",
      }),
    ).replaceAll("<!-- -->", "");
    expect(html).toContain("<li>May 2027: No 10 s speed</li>");
    expect(html).toContain('title="May 2027: No 10 s speed"');
    expect(html).not.toContain("May 2027: 0.0 kn");
    expect(html).toContain("<li>June 2027: 0.0 kn</li>");
    expect(html).toContain("<li>July 2027: 7.8 kn</li>");
  });

  it("rounds chart axes up to a tidy maximum", () => {
    expect(niceMax(42.2)).toBe(48);
    expect(niceMax(9.6)).toBe(10);
    expect(niceMax(17)).toBe(20);
    expect(niceMax(0)).toBe(1);
  });
});

describe("filters in the address", () => {
  // Review of #236: signing in from a filtered view returned to the bare page.
  it("keeps valid filters and the period in the sign-in return path", () => {
    expect(sessionsReturnPath(false, { sport: "kayak", dates: "30d", period: "week" })).toBe(
      "/sessions?sport=kayak&dates=30d",
    );
    expect(sessionsReturnPath(true, { sport: "kayak", period: "year" })).toBe(
      "/sessions/statistics?sport=kayak&period=year",
    );
    expect(sessionsReturnPath(true, { sport: "toString", period: "month", dates: "all" })).toBe(
      "/sessions/statistics",
    );
    expect(sessionsReturnPath(false, {})).toBe("/sessions");
  });

  it("keeps known sports and ranges, and drops the rest", () => {
    expect(validateSessionsSearch({ sport: "kayak", dates: "30d" })).toEqual({
      sport: "kayak",
      dates: "30d",
    });
    expect(validateSessionsSearch({ sport: "toString", dates: "all" })).toEqual({});
    expect(validateSessionsSearch({ sport: 3, dates: "forever" })).toEqual({});
  });
});

// Signed-in pages can't be reached on a preview build, so these render them with the API's
// answers already in the query cache.

const STATS: StatsTotals = {
  sessions: 3,
  distanceM: 35_000,
  movingS: 9000,
  durationS: 10_800,
  bySport: [
    { sport: "sailing", sessions: 2, distanceM: 30_000, movingS: 7000, durationS: 8000 },
    { sport: "kayak", sessions: 1, distanceM: 5000, movingS: 2000, durationS: 2800 },
  ],
};

type PageData = {
  stats: StatsTotals;
  /** The loaded pages, as useSessionsState flattens them. */
  pages: ListSession[][];
  units?: Units;
  badge?: SessionsState["badge"];
};

/**
 * Renders /sessions or /sessions/statistics as the app lays them out (head, then view), in a
 * router with the same paths, feeding the views what the route hooks would.
 */
/** What the next renderPage shows; set before each render (tests in a file run in order). */
let pageData: PageData;

function state(filters: Record<string, unknown>): SessionsState {
  const data = pageData;
  return {
    units: data.units ?? "nautical",
    stats: data.stats,
    sessions: data.pages.flat(),
    filters: validateSessionsSearch(filters),
    error: false,
    retrying: false,
    onRetry: () => {},
    hasMore: data.pages.length < 3,
    loadingMore: false,
    onLoadMore: () => {},
    badge: data.badge,
  };
}

function TestHistory() {
  return createElement(
    SessionHistoryView,
    state(useSearch({ strict: false }) as Record<string, unknown>),
  );
}

function TestStatistics() {
  const search = useSearch({ strict: false }) as Record<string, unknown>;
  return createElement(SessionStatisticsView, {
    ...state(search),
    period: parsePeriod(search.period),
    onPeriodChange: () => {},
  });
}

async function renderPage(path: string, data: PageData): Promise<string> {
  pageData = data;
  const root = createRootRoute({ component: () => createElement(Outlet) });
  const sessions = createRoute({
    getParentRoute: () => root,
    path: "/sessions",
    validateSearch: validateSessionsSearch,
    component: () =>
      createElement(
        "div",
        null,
        createElement(SessionsHead, { statistics: path.startsWith("/sessions/statistics") }),
        createElement(Outlet),
      ),
  });
  const tree = root.addChildren([
    sessions.addChildren([
      createRoute({ getParentRoute: () => sessions, path: "/", component: TestHistory }),
      createRoute({
        getParentRoute: () => sessions,
        path: "/statistics",
        component: TestStatistics,
      }),
    ]),
    createRoute({ getParentRoute: () => root, path: "/s/$id" }),
    createRoute({ getParentRoute: () => root, path: "/support" }),
  ]);
  const router = createRouter({
    routeTree: tree,
    history: createMemoryHistory({ initialEntries: [path] }),
  });
  await router.load();
  return renderToString(createElement(RouterProvider, { router } as never));
}

describe("sessions page", () => {
  const pages: ListSession[][] = [
    [
      session({ id: "s1", title: "Evening race", startedAt: "2027-06-16T18:05:00Z" }),
      session({ id: "s2", startedAt: "2027-06-12T14:20:00Z", sport: "windsurfing" }),
    ],
    [session({ id: "s3", startedAt: "2027-06-02T09:00:00Z", sport: "kayak" })],
  ];

  it("shows totals, month groups across pages and one link per route card", async () => {
    const html = await renderPage("/sessions", { stats: STATS, pages });
    expect(html).toContain('aria-label="Totals"');
    expect(html).toContain("18.9");
    expect(html).toContain("All sports · all dates");
    // One June group holding all three, with its subtotal.
    expect(html.match(/<h2[^>]*>June 2027<\/h2>/g)).toHaveLength(1);
    expect(html).toContain("3 sessions · 32.4 nm · 1 h 36 min");
    for (const id of ["s1", "s2", "s3"]) {
      expect(html.match(new RegExp(`href="/s/${id}"`, "g"))).toHaveLength(1);
    }
    expect(html).toContain(">Evening race</a>");
    expect(html).toContain(">Sat, Jun 12, 2027</a>");
    expect(html).toContain("has-[a:focus-visible]:outline-2");
    // Max 10 s from the summary: 13.5 m/s.
    expect(html).toContain("26.2");
    expect(html.match(/Not for navigation/g)).toHaveLength(3);
    // Sharing is off, so the route passes no visibility icon.
    expect(html).not.toContain("data-badge");
    expect(html).toMatch(/aria-current="page"[^>]*>History</);
    expect(html.match(/aria-current="page"/g)).toHaveLength(1);
    expect(html).toContain('href="/sessions/statistics"');
  });

  it("hides the totals and links the empty state to support when there are no sessions", async () => {
    const html = await renderPage("/sessions", {
      stats: { sessions: 0, distanceM: 0, movingS: 0, durationS: 0, bySport: [] },
      pages: [[]],
    });
    expect(html).not.toContain('aria-label="Totals"');
    expect(html).toContain("No sessions yet");
    expect(html).toContain('href="/support#account"');
  });

  it("says filters apply to the loaded sessions only", async () => {
    const html = await renderPage("/sessions?sport=kayak", { stats: STATS, pages });
    expect(html.replaceAll("<!-- -->", "")).toContain(
      "Filters apply to the 3 sessions loaded so far: 1 match.",
    );
    expect(html).not.toContain('href="/s/s1"');
    expect(html).toContain('href="/s/s3"');
  });

  it("offers Try again in an alert when loading fails", () => {
    const html = renderToString(createElement(LoadError, { retrying: false, onRetry: () => {} }));
    expect(html).toMatch(/^<div role="alert"/);
    expect(html).toContain(">Try again</button>");
  });

  it("shows a badge beside the title only when the route passes one", async () => {
    const html = await renderPage("/sessions", {
      stats: STATS,
      pages,
      badge: (s) => createElement("span", { "data-badge": s.id }),
    });
    expect(html).toContain('data-badge="s1"');
  });

  it("renders no totals before the numbers load", () => {
    const html = renderToString(
      createElement(Totals, { stats: undefined, sessions: [], units: "metric" }),
    );
    expect(html).not.toContain("Totals");
  });
});

describe("statistics page", () => {
  it("charts the loaded sessions, labelled as such, with the by-sport table", async () => {
    const recent = new Date(Date.now() - 2 * 86_400_000).toISOString();
    const html = await renderPage("/sessions/statistics", {
      stats: STATS,
      pages: [[session({ startedAt: recent })]],
    });
    expect(html).toMatch(/<h1[^>]*>Statistics<\/h1>/);
    expect(html).toMatch(/aria-current="page"[^>]*>Statistics</);
    // Review of #236: History was marked current here too.
    expect(html.match(/aria-current="page"/g)).toHaveLength(1);
    expect(html).not.toMatch(/aria-current="page"[^>]*>History</);
    expect(html).toContain("From your most recent session");
    expect(html).toContain("Include 20 more");
    expect(html).toMatch(/aria-pressed="true"[^>]*>Month</);
    for (const title of ["Distance", "Moving time", "Fastest 10 s"]) {
      expect(html).toContain(`aria-label="${title}"`);
    }
    expect(html).toContain("Best 26.2 kn");
    expect(html).toContain(">By sport</h2>");
    expect(html).toMatch(/Sailing<\/span><\/th><td[^>]*>2<\/td>/);
  });
});
