import { describe, expect, it } from "vitest";
import { sessionHint } from "../src/client/lib/session-cookie";
import {
  type Fix,
  fixIndexAt,
  parseTrack,
  percentile,
  positionAt,
  SPEED_BINS,
  segmentsOf,
  speedBin,
  speedLines,
  speedScaleRange,
  speedSeries,
  thin,
  trackForViewer,
} from "../src/client/lib/track";

// The session page's track helpers (src/client/lib/track.ts). Synthetic positions near 0,0.

const fix = (t: number, spd: number | null = 1): Fix => ({ t, lat: t * 1e-5, lon: 0, spd });

describe("parseTrack", () => {
  it("keeps valid fixes sorted by time and rejects other versions", () => {
    const track = parseTrack({
      v: 1,
      startedAt: "2000-01-01T00:00:00.000Z",
      gps: {
        t: [2, 0, 1, 3],
        lat: [0.00002, 0, 0.00001, 95],
        lon: [0, 0, 0, 0],
        spd: [1, null, -1, 1],
      },
      hr: { t: [0.5, 1], bpm: [90, 0] },
      events: [{ t: 1, type: "tack" }, { type: "broken" }],
    });
    expect(track.fixes.map((f) => [f.t, f.spd])).toEqual([
      [0, null],
      [1, null],
      [2, 1],
    ]);
    expect(track.hr).toEqual([{ t: 0.5, bpm: 90 }]);
    expect(track.events).toEqual([{ t: 1, type: "tack" }]);
    expect(track.endT).toBe(2);
    expect(() => parseTrack({ v: 2 })).toThrow();
  });

  it("keeps the optional summary and wind-side flag of a sailing track", () => {
    const summary = { windFrom: 270, windSource: "estimate", windResolved: false, axisVMG: 2 };
    const events = [{ t: 1, type: "tack", data: { resolved: false } }];
    expect(parseTrack({ v: 1, summary, events })).toMatchObject({ summary, events });
    expect(parseTrack({ v: 1 }).summary).toBeUndefined();
  });
});

describe("segmentsOf", () => {
  it("splits at gaps over 5 s and after a resume that follows a pause", () => {
    const fixes = [0, 1, 2, 40, 41, 42, 43].map((t) => fix(t));
    expect(segmentsOf(fixes, [])).toEqual([
      [0, 3],
      [3, 7],
    ]);
    const events = [
      { t: 41.5, type: "pause" },
      { t: 42.5, type: "resume" },
      // A resume without a pause splits nothing.
      { t: 0.5, type: "resume" },
    ];
    expect(segmentsOf(fixes, events)).toEqual([
      [0, 3],
      [3, 6],
      [6, 7],
    ]);
    // A fix marked breakBefore (a privacy gap) starts a segment, even one second apart.
    const marked = fixes.map((f, i) => (i === 1 ? { ...f, breakBefore: true } : f));
    expect(segmentsOf(marked, [])).toEqual([
      [0, 1],
      [1, 3],
      [3, 7],
    ]);
  });
});

describe("replay lookups", () => {
  const track = parseTrack({
    v: 1,
    gps: { t: [0, 4, 100], lat: [0, 0.0001, 0.0002], lon: [0, 0, 0], spd: [1, 3, 2] },
    events: [],
  });

  it("interpolates position and speed inside a segment, nothing in a gap", () => {
    expect(fixIndexAt(track.fixes, -1)).toBe(-1);
    expect(fixIndexAt(track.fixes, 4)).toBe(1);
    const mid = positionAt(track, 2);
    expect(mid?.lat).toBeCloseTo(0.00005);
    expect(mid?.spd).toBeCloseTo(2);
    expect(positionAt(track, 50)).toBeNull();
    expect(positionAt(track, 100)?.lat).toBe(0.0002);
  });
});

describe("analyzed replay", () => {
  it("skips rejected fixes and leaves route gaps blank in the cursor and chart", () => {
    const track = parseTrack({
      v: 1,
      gps: {
        t: [0, 1, 2, 8, 90],
        lat: [0, 0.0045, 0.00014, 0.00058, 0.001],
        lon: [0, 0, 0, 0, 0],
        spd: [8, 45, 8, 8, 8],
        replaySegment: [0, null, 0, 1, 2],
        replaySpd: [8, null, 8, null, 8],
      },
      events: [{ type: "stop", t: 100 }],
    });
    expect(track.fixes.map((point) => point.spd)).toEqual([8, 8, null, 8]);
    expect(track.segments).toEqual([
      [0, 2],
      [2, 3],
      [3, 4],
    ]);
    expect(positionAt(track, 1)?.spd).toBe(8);
    expect(positionAt(track, 5)).toBeNull();
    expect(positionAt(track, 20)).toBeNull();
    expect(positionAt(track, 95)).toBeNull();
    expect(track.endT).toBe(100);
    expect(speedSeries(track, 2)).toEqual([
      { t: 0, value: 8 },
      { t: 2, value: 8 },
      { t: 46, value: null },
      { t: 90, value: 8 },
    ]);
  });

  it("keeps heart rate and elapsed time when every GPS fix was rejected", () => {
    const track = parseTrack({
      v: 1,
      gps: { t: [1], lat: [0], lon: [0], replaySegment: [null], replaySpd: [null] },
      hr: { t: [5, 10], bpm: [90, 92] },
      summary: { elapsed: 12 },
    });
    expect(track.fixes).toEqual([]);
    expect(track.endT).toBe(12);
    expect(track.hr).toEqual([
      { t: 5, bpm: 90 },
      { t: 10, bpm: 92 },
    ]);
  });
});

describe("speedLines", () => {
  it("merges runs in the same speed bin and never joins segments", () => {
    const track = parseTrack({
      v: 1,
      gps: {
        t: [0, 1, 2, 3, 100, 101],
        lat: [0, 0.00001, 0.00002, 0.00003, 0.001, 0.00101],
        lon: [0, 0, 0, 0, 0, 0],
        spd: [1, 1, 1, 4, 1, 1],
      },
      events: [],
    });
    const lines = speedLines(track, { low: 1, high: 4 });
    // Pairs at 1 m/s are the slowest bin; the 1 → 4 pair averages 2.5 m/s, half way up.
    expect(lines.features.map((f) => [f.properties.bin, f.geometry.coordinates.length])).toEqual([
      [0, 3],
      [2, 2],
      [0, 2],
    ]);
  });

  it("draws every pair as unknown without any speeds", () => {
    const track = parseTrack({
      v: 1,
      gps: { t: [0, 1, 2], lat: [0, 0.00001, 0.00002], lon: [0, 0, 0] },
    });
    expect(speedScaleRange(track.fixes)).toBeNull();
    expect(speedLines(track, null).features.map((f) => f.properties.bin)).toEqual([-1]);
  });
});

describe("speed scale", () => {
  it("has the app's five steps", () => {
    expect(SPEED_BINS).toBe(5);
  });

  it("spans the 5th to the 97th percentile, so a spike or a stop doesn't wash it out", () => {
    // 0 … 99 m/s, one fix each: the 5th percentile is 4.95 → index 4, the 97th index 96.
    const fixes = Array.from({ length: 100 }, (_, i) => fix(i, i));
    expect(speedScaleRange(fixes)).toEqual({ low: 4, high: 96 });
    // Unknown speeds are left out, not counted as zero.
    expect(speedScaleRange([...fixes, fix(100, null), fix(101, null)])).toEqual({
      low: 4,
      high: 96,
    });
    // A single spike in a steady session changes nothing.
    const steady = [...Array.from({ length: 99 }, (_, i) => fix(i, 3)), fix(99, 40)];
    expect(speedScaleRange(steady)).toEqual({ low: 3, high: 3 });
  });

  it("bins each speed into one of five steps, clamped at both ends", () => {
    const range = { low: 2, high: 7 };
    expect([0, 2, 2.99, 3, 4.5, 6.99, 7, 30].map((s) => speedBin(s, range))).toEqual([
      0, 0, 0, 1, 2, 4, 4, 4,
    ]);
  });

  it("puts a session at one steady speed in the middle step, as the app does", () => {
    expect(speedBin(3, { low: 3, high: 3 })).toBe(2);
  });

  it("takes the nearest rank below", () => {
    expect(percentile([], 0.5)).toBeNull();
    expect(percentile([5], 0.97)).toBe(5);
    expect(percentile([1, 2, 3, 4], 0.5)).toBe(2);
    expect(percentile([1, 2, 3, 4], 1)).toBe(4);
  });
});

describe("thin", () => {
  it("keeps short series and the last point of long ones", () => {
    expect(thin([1, 2, 3], 5)).toEqual([1, 2, 3]);
    const out = thin(
      Array.from({ length: 1000 }, (_, i) => i),
      10,
    );
    expect(out.length).toBeLessThanOrEqual(11);
    expect(out.at(-1)).toBe(999);
  });
});

describe("trackForViewer", () => {
  it("keeps heart rate for the owner only", () => {
    const track = parseTrack({
      v: 1,
      gps: { t: [0], lat: [0], lon: [0] },
      hr: { t: [0], bpm: [90] },
    });
    expect(trackForViewer(track, true).hr).toHaveLength(1);
    expect(trackForViewer(track, false).hr).toEqual([]);
    expect(trackForViewer(track, false).fixes).toBe(track.fixes);
  });
});

describe("sessionHint", () => {
  const now = 1_000_000_000_000; // ms
  it("refreshes before the access cookie lapses, and not for visitors who never signed in", () => {
    expect(sessionHint("", now)).toBe("none");
    expect(sessionHint("other=1", now)).toBe("none");
    expect(sessionHint(`a=b; mg_web=${now / 1000 + 600}`, now)).toBe("fresh");
    // Within 30 s of expiry, or past it (the access cookie is gone): refresh first.
    expect(sessionHint(`mg_web=${now / 1000 + 20}`, now)).toBe("stale");
    expect(sessionHint(`mg_web=${now / 1000 - 600}; x=y`, now)).toBe("stale");
    expect(sessionHint("mg_web=1", now)).toBe("stale");
  });
});
