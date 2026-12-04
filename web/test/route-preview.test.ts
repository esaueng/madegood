import { describe, expect, it } from "vitest";
import { parseTrack } from "../src/client/lib/track";
import {
  decodePolyline,
  encodePolyline,
  type LatLon,
  PREVIEW_MAX_POINTS,
  PREVIEW_MIN_POINTS,
  PREVIEW_SEGMENT_GAP_S,
  quantizeLat,
  ROUTE_PREVIEW_VERSION,
  type RoutePreview,
  routePreview,
  routePreviews,
  simplifyRuns,
  speedBin,
  speedRange,
} from "../src/server/lib/route-preview";
import {
  arcClearsZones,
  insideZone,
  MERCATOR_MAX_LAT,
  shareTrack,
  type Zone,
} from "../src/server/lib/session-privacy";
import { TrackTooLarge } from "../src/server/lib/track";
import { distanceM } from "../src/server/lib/voyage-sharing";

// Synthetic data only (AGENTS.md): positions near 0,0 and dates in 2022.
const START = "2022-01-01T10:00:00.000Z";
const ID = "6f1c2a3e-8a5b-4c1d-9e2f-0a1b2c3d4e5f";
const M_PER_DEG = (6_371_008.8 * Math.PI) / 180;

type Fix = { lat: number; lon: number; spd?: number | null };

/** A track v1 document, one fix a second unless `extra.t` says otherwise. */
const track = (
  fixes: Fix[],
  extra: Record<string, unknown[]> = {},
  events: { t: number; type: string }[] = [],
) => ({
  v: 1,
  sessionId: ID,
  sport: "kayak",
  startedAt: START,
  gps: {
    t: fixes.map((_, i) => i),
    lat: fixes.map((f) => f.lat),
    lon: fixes.map((f) => f.lon),
    spd: fixes.map((f) => (f.spd === undefined ? 2 : f.spd)),
    crs: fixes.map(() => 0),
    hacc: fixes.map(() => 4),
    ...extra,
  },
  hr: { t: [], bpm: [] },
  events,
});

/** Metres east and north of 0,0 as a fix. */
const at = (east: number, north: number, spd?: number | null): Fix => ({
  lat: north / M_PER_DEG,
  lon: east / M_PER_DEG,
  spd,
});

/** A deterministic PRNG, so failures reproduce. */
function random(seed: number) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = state;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** The preview's points split into runs, as a client draws them. */
function runsOf(preview: RoutePreview): LatLon[][] {
  const points = decodePolyline(preview.polyline);
  const runs: LatLon[][] = [];
  points.forEach((point, i) => {
    if (i === 0 || preview.breaks.includes(i)) runs.push([]);
    runs.at(-1)?.push(point);
  });
  return runs;
}

/** Shape checks every preview must pass. */
function expectWellFormed(preview: RoutePreview) {
  const points = decodePolyline(preview.polyline);
  expect(preview.v).toBe(ROUTE_PREVIEW_VERSION);
  expect(points.length).toBeGreaterThanOrEqual(2);
  expect(points.length).toBeLessThanOrEqual(PREVIEW_MAX_POINTS);
  expect(preview.bins).toMatch(/^[0-4-]*$/);
  expect(preview.bins).toHaveLength(points.length);
  expect([...preview.breaks].sort((a, b) => a - b)).toEqual(preview.breaks);
  expect(new Set(preview.breaks).size).toBe(preview.breaks.length);
  for (const index of preview.breaks) {
    expect(index).toBeGreaterThan(0);
    expect(index).toBeLessThan(points.length);
  }
  // Every run draws a line.
  for (const run of runsOf(preview)) expect(run.length).toBeGreaterThanOrEqual(2);
}

/** What a viewer could see: no point in a zone, no drawn line that may cross one. */
function expectClearOf(preview: RoutePreview, zones: Zone[]) {
  for (const run of runsOf(preview)) {
    run.forEach((point, i) => {
      for (const zone of zones) expect(distanceM(zone, point)).toBeGreaterThan(zone.radiusM);
      expect(insideZone(point, zones)).toBe(false);
      const before = run[i - 1];
      if (before) expect(arcClearsZones(before, point, zones)).toBe(true);
    });
  }
}

describe("encoded polyline", () => {
  it("matches a hand-computed encoding of synthetic points", () => {
    // Worked by hand from the algorithm: each delta (in 1e-5°) is doubled, inverted when
    // negative, cut into 5-bit chunks from the low end (0x20 set on all but the last) and
    // offset by 63. 0 -> "?"; 1 -> 2 -> "A"; -1 -> ~(-2) = 1 -> "@"; 101 -> 202 = 6·32 + 10
    // -> "iE"; -99 -> ~(-198) = 197 = 6·32 + 5 -> "dE"; -2100 -> ~(-4200) = 4199 =
    // (4·32 + 3)·32 + 7 -> "fbC".
    const points = [
      { latE5: 0, lonE5: 0 },
      { latE5: 1, lonE5: 0 },
      { latE5: 0, lonE5: -1 },
      { latE5: 101, lonE5: -100 },
      { latE5: -1999, lonE5: 1 },
    ];
    const encoded = encodePolyline(points);
    expect(encoded).toBe("??A?@@iEdEfbCiE");
    expect(decodePolyline(encoded)).toEqual([
      { lat: 0, lon: 0 },
      { lat: 0.00001, lon: 0 },
      { lat: 0, lon: -0.00001 },
      { lat: 0.00101, lon: -0.001 },
      { lat: -0.01999, lon: 0.00001 },
    ]);
  });

  it("round-trips the extremes of the coordinate range, and rejects bad strings", () => {
    const rand = random(1);
    const points = [
      { latE5: 0, lonE5: 0 },
      { latE5: 9_000_000, lonE5: 18_000_000 },
      { latE5: -9_000_000, lonE5: -18_000_000 },
      { latE5: 1, lonE5: -1 },
      ...Array.from({ length: 200 }, () => ({
        latE5: Math.round((rand() * 2 - 1) * 8_500_000),
        lonE5: Math.round((rand() * 2 - 1) * 18_000_000),
      })),
    ];
    expect(decodePolyline(encodePolyline(points))).toEqual(
      points.map((p) => ({ lat: p.latE5 / 1e5, lon: p.lonE5 / 1e5 })),
    );
    expect(decodePolyline("")).toEqual([]);
    // The example in docs/formats.md, "Route preview v1".
    expect(decodePolyline("??gE?gEgEgEoK?oK")).toEqual([
      { lat: 0, lon: 0 },
      { lat: 0.001, lon: 0 },
      { lat: 0.002, lon: 0.001 },
      { lat: 0.003, lon: 0.003 },
      { lat: 0.003, lon: 0.005 },
    ]);
    expect(() => decodePolyline("??iEdEf")).toThrow();
    expect(() => decodePolyline(" ")).toThrow();
  });
});

describe("speed bins", () => {
  it("bins between the 5th and 97th percentile in five equal steps", () => {
    const speeds = Array.from({ length: 101 }, (_, i) => i / 10); // 0 … 10 m/s
    const range = speedRange(speeds);
    expect(range).toEqual({ low: 0.5, high: 9.7 });
    expect(speedBin(0, range)).toBe(0);
    expect(speedBin(0.5, range)).toBe(0);
    expect(speedBin(0.5 + 9.2 * 0.2 - 1e-9, range)).toBe(0);
    expect(speedBin(0.5 + 9.2 * 0.2 + 1e-9, range)).toBe(1);
    expect(speedBin(5.1, range)).toBe(2);
    expect(speedBin(9.69, range)).toBe(4);
    expect(speedBin(50, range)).toBe(4);
    expect(speedBin(null, range)).toBeNull();
  });

  it("puts every speed in the middle bin when the range has no width, and has none without speeds", () => {
    const range = speedRange([3, 3, 3]);
    expect(range).toEqual({ low: 3, high: 3 });
    expect(speedBin(0, range)).toBe(2);
    expect(speedBin(9, range)).toBe(2);
    expect(speedRange([])).toBeNull();
    expect(speedBin(2, null)).toBeNull();
  });
});

describe("simplification", () => {
  const frame = (fixes: Fix[]) => ({
    x: Float64Array.from(fixes, (f) => f.lon * M_PER_DEG),
    y: Float64Array.from(fixes, (f) => f.lat * M_PER_DEG),
  });

  it("fills a straight line to the minimum, keeping both ends", () => {
    const { x, y } = frame(Array.from({ length: 1000 }, (_, i) => at(0, i * 5)));
    const [kept] = simplifyRuns(x, y, [[0, 1000]]);
    expect(kept).toHaveLength(PREVIEW_MIN_POINTS);
    expect(kept?.[0]).toBe(0);
    expect(kept?.at(-1)).toBe(999);
    // Spread out: no gap more than twice the even spacing.
    const gaps = (kept ?? []).slice(1).map((k, i) => k - (kept?.[i] ?? 0));
    expect(Math.max(...gaps)).toBeLessThanOrEqual(Math.ceil((2 * 999) / (PREVIEW_MIN_POINTS - 1)));
  });

  it("keeps every corner of a zigzag", () => {
    // 10 legs of 50 fixes, 10 m apart, alternating north-east and south-east.
    const fixes: Fix[] = [];
    for (let leg = 0; leg < 10; leg++) {
      for (let i = 0; i < 50; i++) {
        fixes.push(at(leg * 500 + i * 10, (leg % 2 === 0 ? i : 50 - i) * 10));
      }
    }
    const { x, y } = frame(fixes);
    const [kept] = simplifyRuns(x, y, [[0, fixes.length]]);
    const corners = [49, 99, 149, 199, 249, 299, 349, 399, 449];
    for (const corner of corners) {
      // The fix at each turn, or its neighbour on the far side of it.
      expect(kept?.some((k) => Math.abs(k - corner) <= 1)).toBe(true);
    }
  });

  it("never keeps more than the maximum, across runs", () => {
    const rand = random(2);
    let [e, n] = [0, 0];
    const fixes = Array.from({ length: 20_000 }, () => {
      e += rand() * 20 - 10;
      n += rand() * 20 - 10;
      return at(e, n);
    });
    const { x, y } = frame(fixes);
    const runs: [number, number][] = [
      [0, 5000],
      [5000, 5001],
      [5001, 20_000],
    ];
    const kept = simplifyRuns(x, y, runs);
    expect(kept.flat().length).toBe(PREVIEW_MAX_POINTS);
    // The one-fix run draws nothing and is dropped; the others keep their ends.
    expect(kept.map((k) => [k[0], k.at(-1)])).toEqual([
      [0, 4999],
      [5001, 19_999],
    ]);
  });

  it("keeps the longest runs when their ends alone exceed the maximum", () => {
    // 100 runs of 2 fixes; run r is r metres long.
    const fixes = Array.from({ length: 100 }, (_, r) => [
      at(r * 1000, 0),
      at(r * 1000 + r, 0),
    ]).flat();
    const { x, y } = frame(fixes);
    const runs = Array.from({ length: 100 }, (_, r): [number, number] => [2 * r, 2 * r + 2]);
    const kept = simplifyRuns(x, y, runs);
    expect(kept).toHaveLength(PREVIEW_MAX_POINTS / 2);
    expect(kept[0]).toEqual([72, 73]); // run 36, the shortest kept
    expect(kept.at(-1)).toEqual([198, 199]);
  });
});

describe("route previews", () => {
  it("draws a simplified, speed-binned outline of the track", () => {
    // 2000 fixes on a loop: slow for the first half, fast for the second.
    const fixes = Array.from({ length: 2000 }, (_, i) => {
      const angle = (i / 2000) * 2 * Math.PI;
      return at(
        1000 * Math.sin(angle),
        1000 - 1000 * Math.cos(angle),
        i < 1000 ? 1 + (i % 7) * 0.01 : 6,
      );
    });
    const preview = routePreview(track(fixes), []);
    expect(preview).not.toBeNull();
    if (!preview) return;
    expectWellFormed(preview);
    const points = decodePolyline(preview.polyline);
    expect(points.length).toBeGreaterThanOrEqual(PREVIEW_MIN_POINTS);
    expect(points[0]).toEqual({ lat: 0, lon: 0 });
    const last = fixes.at(-1) as Fix;
    expect(points.at(-1)).toEqual({
      lat: Math.round(last.lat * 1e5) / 1e5,
      lon: Math.round(last.lon * 1e5) / 1e5,
    });
    expect(preview.breaks).toEqual([]);
    expect(preview.speedLowMps).toBe(1);
    expect(preview.speedHighMps).toBe(6);
    const half = Math.floor(points.length / 2);
    expect(preview.bins.slice(1, half - 2)).toMatch(/^0+$/);
    expect(preview.bins.slice(half + 2)).toMatch(/^4+$/);
  });

  it("marks stretches without a Doppler speed, and has no range without any", () => {
    const fixes = Array.from({ length: 100 }, (_, i) => at(0, i * 10, null));
    const preview = routePreview(track(fixes), []);
    expect(preview?.bins).toMatch(/^-+$/);
    expect(preview?.speedLowMps).toBeNull();
    expect(preview?.speedHighMps).toBeNull();
  });

  it("breaks at replay segment changes and uses replay speeds", () => {
    const fixes = Array.from({ length: 200 }, (_, i) => at(i * 10, 0, 1));
    const preview = routePreview(
      track(fixes, {
        replaySegment: fixes.map((_, i) => (i < 100 ? 0 : 1)),
        replaySpd: fixes.map((_, i) => i / 10),
      }),
      [],
    );
    expect(preview).not.toBeNull();
    if (!preview) return;
    expectWellFormed(preview);
    expect(preview.breaks).toHaveLength(1);
    const [first, second] = runsOf(preview);
    expect(first?.at(-1)?.lon).toBeCloseTo((99 * 10) / M_PER_DEG, 5);
    expect(second?.[0]?.lon).toBeCloseTo((100 * 10) / M_PER_DEG, 5);
    expect(preview.speedHighMps).toBe(19.3);
  });

  it("has none for a track with nothing to draw, and is bounded like shared tracks", () => {
    expect(routePreview({ v: 2 }, [])).toBeNull();
    expect(routePreview(track([at(0, 0)]), [])).toBeNull();
    // Every fix but one inside the zone.
    const zone = { lat: 0, lon: 0, radiusM: 500 };
    const fixes = [...Array.from({ length: 50 }, (_, i) => at(0, i * 5)), at(0, 2000)];
    expect(routePreview(track(fixes), [zone])).toBeNull();
    expect(() => routePreview(track(fixes), [], 10)).toThrow(TrackTooLarge);
  });

  it("gives the owner the whole track and everyone else the zones cut out", () => {
    // Out and back through a zone around 0,0.
    const zone = { lat: 0, lon: 0, radiusM: 300 };
    const fixes = Array.from({ length: 400 }, (_, i) => at(0, (i - 200) * 5));
    const { owner, shared } = routePreviews(track(fixes), [zone]);
    if (!owner || !shared) throw new Error("expected both previews");
    expectWellFormed(owner);
    expectWellFormed(shared);
    expect(decodePolyline(owner.polyline).some((p) => insideZone(p, [zone]))).toBe(true);
    expectClearOf(shared, [zone]);
    expect(shared.breaks).toHaveLength(1);
    // Without zones, both are the same.
    const plain = routePreviews(track(fixes), []);
    expect(plain.shared).toBe(plain.owner);
  });

  it("never shows a point that rounding moves into a zone", () => {
    // A fix just outside the zone whose rounded position (1e-5°) is inside it, as the apex
    // of a V so simplification keeps it. 90e-5° north is about 100.08 m from 0,0.
    const zone = { lat: 0, lon: 0, radiusM: 100.4 };
    let apex: Fix | null = null;
    for (let north = 100.41; north < 102 && !apex; north += 0.01) {
      const lat = north / M_PER_DEG;
      const rounded = { lat: Math.round(lat * 1e5) / 1e5, lon: 0 };
      if (!insideZone({ lat, lon: 0 }, [zone]) && insideZone(rounded, [zone])) {
        apex = { lat, lon: 0 };
      }
    }
    if (!apex) throw new Error("no such position");
    const toward = Array.from({ length: 100 }, (_, i) => at(-1000 + i * 10, 1100 - i * 10));
    const away = Array.from({ length: 100 }, (_, i) => at((i + 1) * 10, 100 + (i + 1) * 10));
    const fixes = [...toward, apex, ...away];
    const owner = routePreview(track(fixes), []);
    const apexE5 = Math.round(apex.lat * 1e5) / 1e5;
    expect(decodePolyline(owner?.polyline ?? "").some((p) => p.lat === apexE5 && p.lon === 0)).toBe(
      true,
    );
    const shared = routePreview(track(fixes), [zone]);
    if (!shared) throw new Error("expected a preview");
    expectClearOf(shared, [zone]);
  });

  it("never shows a point inside a zone, or a line that may cross one, on random tracks", () => {
    for (let seed = 1; seed <= 40; seed++) {
      const rand = random(seed);
      const zones: Zone[] = Array.from({ length: 1 + Math.floor(rand() * 3) }, () => ({
        lat: ((rand() - 0.5) * 2000) / M_PER_DEG,
        lon: ((rand() - 0.5) * 2000) / M_PER_DEG,
        radiusM: 100 + rand() * 400,
      }));
      // A wandering track across the zones, sometimes fast enough that fixes jump them.
      let [e, n] = [-1500 + rand() * 300, -1500 + rand() * 300];
      const step = 5 + rand() * 60;
      const fixes = Array.from({ length: 3000 }, (_, i) => {
        const heading = Math.PI / 4 + Math.sin(i / (20 + seed)) * 1.2 + (rand() - 0.5) * 0.6;
        e += Math.cos(heading) * step;
        n += Math.sin(heading) * step;
        return at(e, n, rand() * 8);
      });
      const shared = routePreview(track(fixes), zones);
      if (!shared) continue;
      expectWellFormed(shared);
      expectClearOf(shared, zones);
    }
  });
  it("never emits a latitude beyond Web Mercator's limit, and checks what maps draw", () => {
    expect(quantizeLat(85.0511287)).toBe(8_505_112);
    expect(quantizeLat(-85.0511287)).toBe(-8_505_112);
    expect(quantizeLat(85.05112)).toBe(8_505_112);
    expect(quantizeLat(1.000006)).toBe(100_001);
    expect(quantizeLat(-1.000006)).toBe(-100_001);
    // A 2-fix route along the limit, either hemisphere: rounding to 1e-5° would put it at
    // 85.05113°, beyond the limit, where a map clamps it to a position nobody checked.
    for (const sign of [1, -1]) {
      const fixes = [
        { lat: sign * 85.0511287, lon: 0 },
        { lat: sign * 85.0511287, lon: 0.01 },
      ];
      const preview = routePreview(track(fixes), []);
      if (!preview) throw new Error("expected a preview");
      for (const point of decodePolyline(preview.polyline)) {
        expect(Math.abs(point.lat)).toBeLessThanOrEqual(MERCATOR_MAX_LAT);
        expect(point.lat).toBe(sign * 85.05112);
      }
    }
    // Zones beside such routes: every point drawn, as drawn, is clear of them.
    for (let seed = 1; seed <= 20; seed++) {
      const rand = random(100 + seed);
      const fixes = Array.from({ length: 300 }, (_, i) => ({
        lat: MERCATOR_MAX_LAT - rand() * 0.00002,
        lon: i * 0.0002,
      }));
      const zones: Zone[] = [
        {
          lat: MERCATOR_MAX_LAT - 0.0005 + rand() * 0.0001,
          lon: 0.02 + rand() * 0.01,
          radiusM: 50,
        },
      ];
      const preview = routePreview(track(fixes), zones);
      if (!preview) continue;
      expectWellFormed(preview);
      for (const point of decodePolyline(preview.polyline)) {
        expect(Math.abs(point.lat)).toBeLessThanOrEqual(MERCATOR_MAX_LAT);
      }
      expectClearOf(preview, zones);
    }
  });

  it("breaks across a pause and a time gap without a replay projection, as the map does", () => {
    // Two legs a pause apart: fixes at 0, 1, 601 and 602 s.
    const fixes = [at(0, 0), at(0, 10), at(5000, 0), at(5000, 10)];
    const paused = track(fixes, { t: [0, 1, 601, 602] }, [
      { t: 1.5, type: "pause" },
      { t: 600, type: "resume" },
    ]);
    expect(routePreview(paused, [])?.breaks).toEqual([2]);
    // A resume without a pause before it breaks nothing; a gap over 5 s still does.
    const gap = PREVIEW_SEGMENT_GAP_S + 1;
    const resumed = track(fixes, { t: [0, 1, 1 + gap, 2 + gap] }, [{ t: 1.5, type: "resume" }]);
    expect(routePreview(resumed, [])?.breaks).toEqual([2]);
    const close = track(fixes, { t: [0, 1, 2, 3] }, [{ t: 1.5, type: "resume" }]);
    expect(routePreview(close, [])?.breaks).toEqual([]);

    // The runs are the session map's segments (client/lib/track.ts), point for point.
    const rand = random(7);
    const many: Fix[] = [];
    const t: number[] = [];
    let clock = 0;
    for (let i = 0; i < 400; i++) {
      clock += rand() < 0.03 ? 6 + rand() * 30 : 1;
      t.push(clock);
      many.push(at(i * 10, Math.sin(i / 10) * 50));
    }
    const events = [
      { t: t[100] as number, type: "pause" },
      { t: (t[150] as number) - 0.5, type: "resume" },
      { t: t[300] as number, type: "pause" },
      { t: (t[320] as number) - 0.5, type: "resume" },
    ];
    const doc = track(many, { t }, events);
    const preview = routePreview(doc, []);
    if (!preview) throw new Error("expected a preview");
    const map = parseTrack(shareTrack(doc, [], null));
    const segments = map.segments.filter(([from, to]) => to - from >= 2);
    const runs = runsOf(preview);
    expect(runs).toHaveLength(segments.length);
    const rounded = (f: { lat: number; lon: number }) => ({
      lat: Math.round(f.lat * 1e5) / 1e5,
      lon: Math.round(f.lon * 1e5) / 1e5,
    });
    runs.forEach((run, k) => {
      const [from, to] = segments[k] as [number, number];
      expect(run[0]).toEqual(rounded(map.fixes[from] as Fix));
      expect(run.at(-1)).toEqual(rounded(map.fixes[to - 1] as Fix));
    });
  });

  it("treats speeds that are not physical as unknown, keeping both ends of the scale", () => {
    const fixes = [at(0, 0, 1), at(0, 10, 1e308), at(0, 20, 1e308), at(0, 30, 51)];
    const preview = routePreview(track(fixes), []);
    if (!preview) throw new Error("expected a preview");
    expect(preview.speedLowMps).toBe(1);
    expect(preview.speedHighMps).toBe(1);
    expect(preview.bins).toBe("2---");
    for (const speeds of [
      [Number.MAX_VALUE, 1e308],
      [-1, 60],
    ]) {
      const odd = routePreview(track(speeds.map((s, i) => at(0, i * 10, s))), []);
      expect([odd?.speedLowMps, odd?.speedHighMps]).toEqual([null, null]);
      expect(odd?.bins).toBe("--");
    }
  });
});
