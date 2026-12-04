import { createElement, type ReactNode } from "react";
import { renderToString } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { SessionDetailLayout } from "../src/client/components/session/detail-layout";
import {
  MapControls,
  MapFallback,
  MapFrame,
  MapLegend,
} from "../src/client/components/session/map-chrome";
import {
  MANEUVER_TABLE_FROM,
  MANEUVERS_COLLAPSED,
  median,
  SportSection,
  type SportSession,
} from "../src/client/components/session/sport-section";
import {
  chartsFor,
  fraction,
  HEART_RATE_DOMAIN,
  heartRateRange,
  MIN_SPEED_AXIS,
  maneuverTimes,
  nextNiceStep,
  niceStep,
  resolveDomain,
  speedDomain,
  tickLabel,
  timeTicks,
  valueTicks,
} from "../src/client/lib/chart-scale";
import type { Sport, Units } from "../src/client/lib/domain";
import { toSpeed } from "../src/client/lib/format";
import { MAP_UNAVAILABLE_MESSAGE } from "../src/client/lib/map-support";
import { isUserMove, RouteRefit } from "../src/client/lib/route-refit";
import {
  type KeyTarget,
  listenForEscape,
  mapPadding,
  PANEL_INSET,
  PANEL_MIN_WIDTH,
  PANEL_WIDTH,
  QUERIES,
  SPLIT_MIN_WIDTH,
  sessionLayoutFor,
} from "../src/client/lib/session-layout";
import type { Track, TrackEvent } from "../src/client/lib/track";

// Synthetic sessions only: no real places, dates or devices.
function session(sport: Sport, overrides: Partial<SportSession> = {}): SportSession {
  return { sport, summary: null, distanceM: 8964, ...overrides };
}

function track(events: TrackEvent[] = [], summary?: Record<string, unknown>): Track {
  return {
    startedAt: "2027-06-16T18:05:00Z",
    fixes: [],
    segments: [],
    hr: [],
    events,
    endT: 3000,
    ...(summary ? { summary } : {}),
  };
}

const maneuver = (t: number, type: "tack" | "gybe", durationS: number, resolved = true) => ({
  t,
  type,
  data: { durationS, resolved, auto: true },
});

const render = (node: ReactNode) => renderToString(node);
const sportSection = (s: SportSession, t: Track | null = null) =>
  render(createElement(SportSection, { session: s, track: t, units: "nautical" }));
const sections = (html: string) => [...html.matchAll(/data-section="([^"]+)"/g)].map((m) => m[1]);
const count = (html: string, needle: string) => html.split(needle).length - 1;

describe("session layout breakpoints", () => {
  it("floats the panel from 1100 px, splits from 900 px and uses the sheet below", () => {
    expect(sessionLayoutFor(1440)).toBe("panel");
    expect(sessionLayoutFor(PANEL_MIN_WIDTH)).toBe("panel");
    expect(sessionLayoutFor(PANEL_MIN_WIDTH - 1)).toBe("split");
    expect(sessionLayoutFor(1000)).toBe("split");
    expect(sessionLayoutFor(SPLIT_MIN_WIDTH)).toBe("split");
    expect(sessionLayoutFor(SPLIT_MIN_WIDTH - 1)).toBe("sheet");
    expect(sessionLayoutFor(390)).toBe("sheet");
  });

  it("pads the map so the route clears the floating panel and the controls", () => {
    const panel = mapPadding("panel");
    expect(panel.left).toBeGreaterThan(PANEL_INSET + PANEL_WIDTH);
    expect(panel.right).toBeGreaterThan(44);
    // The split and sheet layouts have nothing over the map's left side.
    expect(mapPadding("split").left).toBeLessThan(PANEL_WIDTH);
    expect(mapPadding("sheet").left).toBeLessThan(PANEL_WIDTH);
    // The sheet covers the map's bottom edge.
    expect(mapPadding("sheet").bottom).toBeGreaterThan(mapPadding("sheet").top);
  });

  it("keeps the CSS breakpoints and panel width in step with the constants", () => {
    const html = render(
      createElement(SessionDetailLayout, { map: createElement("div") }, createElement("section")),
    );
    expect(html).toContain(`min-[${SPLIT_MIN_WIDTH}px]:grid-cols-[minmax(0,1fr)_${PANEL_WIDTH}px]`);
    expect(html).toContain(`min-[${PANEL_MIN_WIDTH}px]:w-[${PANEL_WIDTH}px]`);
    expect(html).toContain(`min-[${PANEL_MIN_WIDTH}px]:left-4`);
    // The legend sits just right of the floating panel.
    const legend = render(
      createElement(MapLegend, { range: { low: 1, high: 4 }, units: "nautical" }),
    );
    expect(legend).toContain(
      `min-[${PANEL_MIN_WIDTH}px]:left-[${PANEL_INSET * 2 + PANEL_WIDTH}px]`,
    );
  });
});

describe("session page focus order", () => {
  const page = () =>
    render(
      createElement(
        SessionDetailLayout,
        {
          map: createElement(MapFrame, {
            map: createElement("canvas", { tabIndex: 0, "aria-label": "Map" }),
            controls: createElement(MapControls, {
              onZoomIn: () => {},
              onZoomOut: () => {},
              seamarks: false,
              onSeamarksChange: () => {},
            }),
            legend: createElement(MapLegend, { range: { low: 1, high: 4 }, units: "nautical" }),
          }),
        },
        createElement("section", null, createElement("a", { href: "/sessions" }, "Sessions")),
        createElement("button", { type: "button" }, "Play replay"),
      ),
    );

  it("puts the panel first and the map and its controls after it", () => {
    const html = page();
    const order = [
      "<aside",
      'aria-label="Expand the details over the map"',
      'href="/sessions"',
      "Play replay",
      "data-session-map",
      'aria-label="Map"',
      'aria-label="Zoom in"',
      'aria-label="Zoom out"',
      'aria-label="Map layers"',
    ].map((needle) => html.indexOf(needle));
    expect(order.every((i) => i >= 0)).toBe(true);
    expect(order).toEqual([...order].sort((a, b) => a - b));
  });

  it("gives the map controls 44 px targets and a collapsed layers menu", () => {
    const html = render(
      createElement(MapControls, {
        onZoomIn: () => {},
        onZoomOut: () => {},
        seamarks: false,
        onSeamarksChange: () => {},
      }),
    );
    expect(count(html, "size-11")).toBe(3);
    expect(html).toContain('aria-expanded="false"');
    expect(html).toMatch(/<div id="[^"]+" hidden=""/);
    expect(html).toContain("Seamarks (OpenSeaMap)");
  });

  it("labels the phone sheet's handle and leaves the map focusable while collapsed", () => {
    const html = page();
    expect(html).toMatch(/<button[^>]*aria-expanded="false"[^>]*aria-label="Expand the details/);
    expect(html).not.toContain("inert");
  });

  it("marks every map as not for navigation", () => {
    expect(page()).toContain("Not for navigation");
  });
});

describe("WebGL 2 fallback", () => {
  it("shows a compact notice with no speed legend", () => {
    const html = render(createElement(MapFallback));
    expect(html).toContain(MAP_UNAVAILABLE_MESSAGE.replace(/'/g, "&#x27;"));
    expect(html).toContain('role="status"');
    expect(html).not.toContain("data-legend");
    expect(html).not.toMatch(/h-\[|vh|min-h-/);
  });

  it("drops the map and lays the panel out as one column", () => {
    const html = render(
      createElement(SessionDetailLayout, { map: null }, createElement(MapFallback)),
    );
    expect(html).toContain("<aside");
    expect(html).not.toContain("data-session-map");
    expect(html).not.toContain("data-legend");
    expect(html).not.toContain("data-map-controls");
    expect(html).not.toContain("aria-expanded");
  });

  it("shows the legend with a drawn map", () => {
    const html = render(
      createElement(MapFrame, {
        map: null,
        controls: null,
        legend: createElement(MapLegend, { range: { low: 1, high: 4 }, units: "nautical" }),
      }),
    );
    expect(html).toContain("data-legend");
    expect(html).toContain("Track colors: speed from 1.9 to 7.8 kn");
  });
});

describe("chart scales", () => {
  it("fits heart rate from 10 bpm under its lowest reading to 5 over its highest", () => {
    expect(HEART_RATE_DOMAIN).toEqual(["dataMin - 10", "dataMax + 5"]);
    expect(heartRateRange([112, 150, 131])).toEqual([102, 155]);
    expect(heartRateRange([])).toBeNull();
    // It never starts at 0.
    expect(heartRateRange([90, 160])?.[0]).toBe(80);
  });

  it("resolves Recharts-style domains", () => {
    expect(resolveDomain([0, "dataMax + 2"], [3, 5, null])).toEqual([0, 7]);
    expect(resolveDomain(["dataMin", "dataMax"], [4, 4])).toEqual([3, 5]);
  });

  it("starts speed at 0 and ends on a nice tick", () => {
    expect(speedDomain([0.5, 8.3, null])).toEqual([0, 10]);
    expect(speedDomain([3.9])).toEqual([0, 4]);
    expect(speedDomain([])).toEqual([0, 1]);
    expect(valueTicks(0, 10)).toEqual([0, 2.5, 5, 7.5, 10]);
    expect(valueTicks(102, 155)).toEqual([110, 120, 130, 140, 150]);
    expect(niceStep(53, 4)).toBe(20);
  });

  it("labels ticks with the decimals the step needs", () => {
    expect([0, 2.5, 5, 7.5, 10].map((v) => tickLabel(v, [0, 2.5, 5, 7.5, 10]))).toEqual([
      "0",
      "2.5",
      "5",
      "7.5",
      "10",
    ]);
    expect(tickLabel(140, [120, 140, 160])).toBe("140");
  });

  it("labels time in minutes, then hours, without crowding the unit", () => {
    const short = timeTicks(49.5 * 60);
    expect(short.unit).toBe("min");
    expect(short.ticks.map((t) => t.label)).toEqual(["0", "10", "20", "30", "40"]);
    const long = timeTicks(5 * 3600);
    expect(long.unit).toBe("h");
    expect(long.ticks.map((t) => t.label)).toEqual(["0", "1", "2", "3", "4"]);
    expect(fraction(15, 0, 60)).toBe(0.25);
  });

  it("puts a tick on the speed chart for each tack and gybe", () => {
    const t = track([
      { t: 10, type: "start" },
      maneuver(60, "tack", 9),
      { t: 90, type: "lap" },
      maneuver(188, "gybe", 7),
    ]);
    expect(maneuverTimes(t)).toEqual([60, 188]);
  });
});

describe("sport section", () => {
  it("lists a sailing session's tacks and gybes with counts and the median tack", () => {
    const events = [
      maneuver(60, "tack", 9.1),
      maneuver(188, "tack", 10.3),
      maneuver(340, "gybe", 7.9),
      maneuver(476, "tack", 8.0),
    ];
    const html = sportSection(session("sailing"), track(events));
    expect(sections(html)).toEqual(["maneuvers"]);
    expect(html).toContain("Tacks and gybes");
    expect(html).toMatch(/Tacks<\/dt>.*?>3</s);
    expect(html).toMatch(/Gybes<\/dt>.*?>1</s);
    expect(html).toMatch(/Median tack<\/dt>.*?>9\.1</s);
    expect(count(html, "<li")).toBe(4);
    expect(html).not.toContain("Show all");
    expect(html).not.toContain("<table");
  });

  it("calls a maneuver with an unknown wind side 'Tack or gybe'", () => {
    const html = sportSection(session("sailing"), track([maneuver(60, "tack", 6, false)]));
    expect(html).toContain("Tack or gybe");
    expect(html).toMatch(/Median duration<\/dt>.*?>6\.0</s);
    expect(html).not.toContain(">Tacks<");
  });

  it("collapses a long list behind Show all, and uses the table from about 20 rows", () => {
    const some = Array.from({ length: MANEUVERS_COLLAPSED + 3 }, (_, i) =>
      maneuver(60 * (i + 1), "tack", 8),
    );
    const list = sportSection(session("sailing"), track(some));
    expect(count(list, "<li")).toBe(MANEUVERS_COLLAPSED);
    expect(list).toContain(`Show all ${some.length}`);
    expect(list).toMatch(/aria-expanded="false" aria-controls="[^"]+"/);

    const many = Array.from({ length: MANEUVER_TABLE_FROM }, (_, i) =>
      maneuver(60 * (i + 1), i % 3 === 0 ? "gybe" : "tack", 8),
    );
    const table = sportSection(session("sailing"), track(many));
    expect(table).toContain("<table");
    expect(table).toContain(">Duration<");
    expect(count(table, '<tr class="border-t"')).toBe(MANEUVERS_COLLAPSED);
    expect(table).toContain(`Show all ${MANEUVER_TABLE_FROM}`);
  });

  it("shows the sailing wind summary, with the track's taking precedence", () => {
    const s = session("sailing", {
      summary: { windFrom: 200, windResolved: true, windSource: "user", upwindVMG: 2 },
    });
    const fromSession = sportSection(s, null);
    expect(sections(fromSession)).toEqual(["sailing-wind"]);
    expect(fromSession).toContain("200° true");
    const fromTrack = sportSection(s, track([], { windFrom: 10, windResolved: true }));
    expect(fromTrack).toContain("10° true");
  });

  it("shows a windsurfing session's speed bests", () => {
    const html = sportSection(
      session("windsurfing", { summary: { best100m: 10, alpha500: 9, best5x10s: 8.5 } }),
    );
    expect(sections(html)).toEqual(["speed-bests"]);
    expect(html).toContain("100 m");
    expect(html).toContain("Alpha 500");
    expect(html).toContain("19.4"); // 10 m/s in knots
  });

  it("shows a paddling session's laps, and strokes only once the summary has them", () => {
    const laps = [
      { distance: 3333.6, movingTime: 1759, auto: true },
      { distance: 3333.6, movingTime: 1824 },
    ];
    for (const sport of ["kayak", "canoe", "sup"] as const) {
      const html = sportSection(session(sport, { summary: { laps } }));
      expect(sections(html)).toEqual(["laps"]);
      expect(html).toContain("1.80 nm");
      expect(html).toContain("29:19");
      expect(html).not.toContain("Strokes");
    }
    const withStrokes = sportSection(session("kayak", { summary: { laps, strokes: 6115 } }));
    expect(sections(withStrokes)).toEqual(["strokes", "laps"]);
    expect(withStrokes).toContain("6,115");
    expect(withStrokes).toContain("1.47"); // 8964 m over 6115 strokes
  });

  it("shows only the distance for motorboating", () => {
    const html = sportSection(
      session("motorboating", {
        summary: { laps: [{ distance: 1000, movingTime: 300 }], best100m: 12 },
      }),
      track([maneuver(60, "tack", 9)]),
    );
    expect(sections(html)).toEqual(["trip"]);
    expect(html).toMatch(/>4\.84<.*?>nm</);
    expect(html).not.toContain("Laps");
    expect(html).not.toContain("Speed bests");
    expect(html).not.toContain("Tack");
  });

  it("shows nothing it has no data for", () => {
    expect(sections(sportSection(session("sailing"), track()))).toEqual([]);
    expect(sections(sportSection(session("windsurfing")))).toEqual([]);
    expect(sections(sportSection(session("kayak")))).toEqual([]);
  });

  it("takes the median of an even count as the mean of the middle two", () => {
    expect(median([3, 1, 2])).toBe(2);
    expect(median([4, 1, 3, 2])).toBe(2.5);
    expect(median([])).toBeNull();
  });
});

// Review of #238 (blocking): a near-still track made the step loop spin forever.
describe("chart scales terminate for any speed", () => {
  const units: Units[] = ["nautical", "metric", "imperial"];
  const maxima = [
    1e-9,
    0,
    Number.NaN,
    Number.POSITIVE_INFINITY,
    0.3,
    37,
    1e9,
    1e300,
    Number.MAX_VALUE,
  ];

  it("gives every top speed in every unit a finite axis of at least one unit", () => {
    for (const unit of units) {
      for (const mps of maxima) {
        const value = toSpeed(mps, unit);
        const [low, high] = speedDomain([value, null]);
        expect(low).toBe(0);
        expect(Number.isFinite(high)).toBe(true);
        expect(high).toBeGreaterThanOrEqual(MIN_SPEED_AXIS);
        if (Number.isFinite(value)) expect(high).toBeGreaterThanOrEqual(value);
        const ticks = valueTicks(low, high);
        expect(ticks.length).toBeGreaterThanOrEqual(1);
        expect(ticks.length).toBeLessThanOrEqual(5);
        expect(ticks.every(Number.isFinite)).toBe(true);
      }
    }
    expect(speedDomain([1e-9 * (3600 / 1852)])).toEqual([0, 1]);
  });

  it("ends on degenerate and extreme ranges", () => {
    expect(valueTicks(0, 1e-10).length).toBeLessThanOrEqual(5);
    expect(valueTicks(0, 1e-320).length).toBeLessThanOrEqual(5);
    expect(valueTicks(0, Number.MAX_VALUE).length).toBeLessThanOrEqual(5);
    expect(valueTicks(4, 4)).toEqual([4]);
    expect(valueTicks(5, 4)).toEqual([5]);
    expect(valueTicks(Number.NaN, 4)).toEqual([]);
    expect(valueTicks(0, Number.POSITIVE_INFINITY)).toEqual([0]);
  });

  it("grows the step strictly, by a relative margin at any scale", () => {
    for (const step of [1e-10, 1e-10 * 1.01, 1, 2, 2.5, 5, 7, 1e12]) {
      expect(nextNiceStep(step)).toBeGreaterThan(step * 1.2);
    }
    expect(niceStep(1e-10, 1)).toBeCloseTo(1e-10, 20);
    expect(niceStep(1.01e-10, 1)).toBeCloseTo(2e-10, 20);
    expect(niceStep(Number.NaN, 4)).toBe(1);
  });
});

// Review of #238 (blocking): at exactly 899 px the handle showed but the sheet didn't expand.
describe("sheet breakpoint boundaries", () => {
  it("puts 899 px in the sheet and 900, 1099 and 1100 px in the wider layouts", () => {
    expect(sessionLayoutFor(899)).toBe("sheet");
    expect(sessionLayoutFor(900)).toBe("split");
    expect(sessionLayoutFor(1099)).toBe("split");
    expect(sessionLayoutFor(1100)).toBe("panel");
    expect(QUERIES).toEqual({
      panel: `(min-width: ${PANEL_MIN_WIDTH}px)`,
      split: `(min-width: ${SPLIT_MIN_WIDTH}px)`,
    });
  });

  it("uses complementary CSS boundaries for the handle and the expanded sheet", () => {
    // Tailwind v4: min-[900px] is width >= 900px and max-[900px] is width < 900px.
    const source = render(
      createElement(SessionDetailLayout, { map: createElement("div") }, createElement("section")),
    );
    expect(source).toContain(`min-[${SPLIT_MIN_WIDTH}px]:hidden`);
    const layoutModule = Object.values(
      import.meta.glob("../src/client/components/session/detail-layout.tsx", {
        query: "?raw",
        import: "default",
        eager: true,
      }),
    )[0] as string;
    const maxBreakpoints = new Set([...layoutModule.matchAll(/max-\[(\d+)px\]/g)].map((m) => m[1]));
    const minBreakpoints = new Set([...layoutModule.matchAll(/min-\[(\d+)px\]/g)].map((m) => m[1]));
    expect([...maxBreakpoints]).toEqual([String(SPLIT_MIN_WIDTH)]);
    expect([...minBreakpoints].sort()).toEqual([String(PANEL_MIN_WIDTH), String(SPLIT_MIN_WIDTH)]);
  });
});

// Review of #238: Escape stopped collapsing the sheet once focus left it.
describe("sheet Escape", () => {
  function fakeDocument() {
    const listeners = new Set<(event: { key?: string; defaultPrevented?: boolean }) => void>();
    const target: KeyTarget = {
      addEventListener: (_type, listener) => listeners.add(listener),
      removeEventListener: (_type, listener) => listeners.delete(listener),
    };
    const press = (key: string, defaultPrevented = false) => {
      for (const listener of listeners) listener({ key, defaultPrevented });
    };
    return { target, press, listeners };
  }

  it("collapses on Escape anywhere in the document until cleaned up", () => {
    const doc = fakeDocument();
    let collapsed = 0;
    const stop = listenForEscape(doc.target, () => collapsed++);
    doc.press("Tab");
    doc.press("Escape", true); // a menu handled it
    expect(collapsed).toBe(0);
    doc.press("Escape");
    expect(collapsed).toBe(1);
    stop();
    expect(doc.listeners.size).toBe(0);
    doc.press("Escape");
    expect(collapsed).toBe(1);
  });

  it("does nothing outside a browser", () => {
    expect(() => listenForEscape(null, () => {})()).not.toThrow();
  });
});

// Review of #238: a resize within one layout could leave the route clipped.
describe("route refit", () => {
  function fakeTimers() {
    let next = 1;
    const pending = new Map<number, () => void>();
    return {
      timers: {
        setTimeout: (callback: () => void) => {
          const id = next++;
          pending.set(id, callback);
          return id;
        },
        clearTimeout: (id: unknown) => pending.delete(id as number),
      },
      flush: () => {
        for (const [id, callback] of [...pending]) {
          pending.delete(id);
          callback();
        }
      },
      pending,
    };
  }

  it("refits once after a burst of resizes", () => {
    const t = fakeTimers();
    let fits = 0;
    const refit = new RouteRefit(() => fits++, 150, t.timers);
    refit.request();
    refit.request();
    refit.request();
    expect(t.pending.size).toBe(1);
    t.flush();
    expect(fits).toBe(1);
  });

  it("never refits after the person pans or zooms", () => {
    const t = fakeTimers();
    let fits = 0;
    const refit = new RouteRefit(() => fits++, 150, t.timers);
    refit.request();
    refit.markUserMoved();
    expect(t.pending.size).toBe(0);
    refit.request();
    t.flush();
    expect(fits).toBe(0);
    expect(refit.userMoved).toBe(true);
  });

  it("tells the person's moves from the map's own fits", () => {
    expect(isUserMove({ originalEvent: {} })).toBe(true);
    expect(isUserMove({})).toBe(false);
    expect(isUserMove({ originalEvent: undefined })).toBe(false);
  });
});

// Review of #238: a track with fixes but no Doppler speeds reserved a speed chart.
describe("chart placeholders", () => {
  const fix = (t: number, spd: number | null) => ({ t, lat: 0, lon: 0, spd });

  it("counts only the charts that will draw", () => {
    const noSpeeds = {
      fixes: [fix(0, null), fix(1, null)],
      segments: [[0, 2]] as [number, number][],
      hr: [],
    };
    expect(chartsFor(noSpeeds)).toEqual({ speed: false, heartRate: false });
    const oneSpeed = { ...noSpeeds, fixes: [fix(0, null), fix(1, 2.5)] };
    expect(chartsFor(oneSpeed).speed).toBe(true);
    expect(chartsFor({ ...noSpeeds, hr: [{ t: 0, bpm: 100 }] }).heartRate).toBe(false);
    expect(
      chartsFor({
        ...noSpeeds,
        hr: [
          { t: 0, bpm: 100 },
          { t: 5, bpm: 104 },
        ],
      }).heartRate,
    ).toBe(true);
    // A speed outside every segment isn't plotted.
    expect(chartsFor({ ...oneSpeed, segments: [[0, 1]] }).speed).toBe(false);
  });
});
