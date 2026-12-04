// Track v1 (docs/formats.md) for the session page: decoding, segments, replay lookups and
// the speed-colored map geometry. Pure functions, so tests run them without a browser.

export type Fix = {
  t: number;
  lat: number;
  lon: number;
  spd: number | null;
  /** No line may join this fix to the one before it (a shared track's privacy gap). */
  breakBefore?: boolean;
};
export type HeartRate = { t: number; bpm: number };
export type TrackEvent = { t: number; type: string; data?: Record<string, unknown> | null };

export type Track = {
  startedAt: string;
  /** Valid fixes sorted by time. */
  fixes: Fix[];
  /** Index ranges [from, to) into `fixes`; lines are never drawn between segments. */
  segments: [number, number][];
  hr: HeartRate[];
  events: TrackEvent[];
  summary?: Record<string, unknown>;
  /** Seconds from start to the last sample. */
  endT: number;
};

/** Fallback for tracks without replay metadata (SessionReplayTimeline.maxRouteGap). */
export const SEGMENT_GAP_S = 5;

const finite = (value: unknown): value is number =>
  typeof value === "number" && Number.isFinite(value);

const column = (source: Record<string, unknown> | undefined, key: string): unknown[] =>
  Array.isArray(source?.[key]) ? (source[key] as unknown[]) : [];

// Manual and auto pauses are both `pause`/`resume` events (docs/metrics.md).
const isPause = (type: string) => type === "pause";
const isResume = (type: string) => type === "resume";

export function parseTrack(json: unknown): Track {
  const doc = (json ?? {}) as Record<string, unknown>;
  if (doc.v !== 1) throw new Error("Unsupported track version");
  const gps = doc.gps as Record<string, unknown> | undefined;
  const t = column(gps, "t");
  const lat = column(gps, "lat");
  const lon = column(gps, "lon");
  const replaySegment = Array.isArray(gps?.replaySegment) ? column(gps, "replaySegment") : null;
  const spd = column(gps, replaySegment ? "replaySpd" : "spd");
  // Privacy gaps name the stored index of the fix after them (docs/formats.md), so equal
  // timestamps on both sides of a zone cannot hide the break.
  const breakIndexes = new Set<number>();
  for (const event of Array.isArray(doc.events) ? doc.events : []) {
    const index = (event as TrackEvent | null)?.data?.index;
    if ((event as TrackEvent | null)?.type === "privacyGap" && finite(index)) {
      breakIndexes.add(index);
    }
  }
  const indexed: { fix: Fix; segment: unknown }[] = [];
  for (let i = 0; i < t.length; i++) {
    if (replaySegment && !Number.isSafeInteger(replaySegment[i])) continue;
    const [ti, la, lo, sp] = [t[i], lat[i], lon[i], spd[i]];
    if (!finite(ti) || !finite(la) || !finite(lo) || Math.abs(la) > 90 || Math.abs(lo) > 180) {
      continue;
    }
    const fix: Fix = { t: ti, lat: la, lon: lo, spd: finite(sp) && sp >= 0 ? sp : null };
    if (breakIndexes.has(i)) fix.breakBefore = true;
    indexed.push({ fix, segment: replaySegment?.[i] });
  }
  // Stable sort: equal times keep their stored order (docs/formats.md).
  indexed.sort((a, b) => a.fix.t - b.fix.t);
  const fixes = indexed.map(({ fix, segment }, i) => {
    if (i > 0 && segment !== indexed[i - 1]?.segment) fix.breakBefore = true;
    return fix;
  });

  const hrSource = doc.hr as Record<string, unknown> | undefined;
  const hrT = column(hrSource, "t");
  const bpm = column(hrSource, "bpm");
  const hr: HeartRate[] = [];
  for (let i = 0; i < hrT.length; i++) {
    const [ti, b] = [hrT[i], bpm[i]];
    if (finite(ti) && finite(b) && b > 0) hr.push({ t: ti, bpm: b });
  }
  hr.sort((a, b) => a.t - b.t);

  const events: TrackEvent[] = (Array.isArray(doc.events) ? doc.events : [])
    .filter(
      (e): e is TrackEvent =>
        typeof e === "object" && e !== null && finite(e.t) && typeof e.type === "string",
    )
    .sort((a, b) => a.t - b.t);

  const elapsed = (doc.summary as Record<string, unknown> | undefined)?.elapsed;
  const endT = Math.max(
    fixes.at(-1)?.t ?? 0,
    hr.at(-1)?.t ?? 0,
    events.at(-1)?.t ?? 0,
    finite(elapsed) ? elapsed : 0,
  );
  return {
    startedAt: typeof doc.startedAt === "string" ? doc.startedAt : "",
    fixes,
    segments: replaySegment ? segmentsOf(fixes, [], Infinity) : segmentsOf(fixes, events),
    hr,
    events,
    ...(typeof doc.summary === "object" && doc.summary !== null && !Array.isArray(doc.summary)
      ? { summary: doc.summary as Record<string, unknown> }
      : {}),
    endT,
  };
}

/**
 * Splits at time gaps over SEGMENT_GAP_S, at the first fix after a resume that follows a
 * pause, and before every fix marked `breakBefore` (privacy gaps, matched by index).
 */
export function segmentsOf(
  fixes: Fix[],
  events: TrackEvent[],
  maxGap = SEGMENT_GAP_S,
): [number, number][] {
  const breaks: number[] = [];
  let paused = false;
  for (const event of events) {
    if (isPause(event.type)) paused = true;
    else if (isResume(event.type) && paused) {
      paused = false;
      breaks.push(event.t);
    }
  }
  const segments: [number, number][] = [];
  let from = 0;
  let nextBreak = 0;
  const t = (i: number) => (fixes[i] as Fix).t;
  for (let i = 1; i <= fixes.length; i++) {
    let split = i === fixes.length || t(i) - t(i - 1) > maxGap || fixes[i]?.breakBefore === true;
    while (i < fixes.length && nextBreak < breaks.length && (breaks[nextBreak] as number) <= t(i)) {
      if ((breaks[nextBreak] as number) > t(i - 1)) split = true;
      nextBreak++;
    }
    if (split) {
      if (i > from) segments.push([from, i]);
      from = i;
    }
  }
  return segments;
}

/** Longitude change from `a` to `b` the short way round, degrees in [-180, 180). */
export const lonDelta = (a: number, b: number) => ((((b - a) % 360) + 540) % 360) - 180;

/** A longitude in [-180, 180). */
export const wrapLon = (lon: number) => ((((lon + 180) % 360) + 360) % 360) - 180;

/** Index of the last fix at or before `t`, or -1. Binary search over sorted times. */
export function fixIndexAt(fixes: Fix[], t: number): number {
  let lo = 0;
  let hi = fixes.length - 1;
  let found = -1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if ((fixes[mid] as Fix).t <= t) {
      found = mid;
      lo = mid + 1;
    } else hi = mid - 1;
  }
  return found;
}

/** The interpolated position and speed at `t`, within a segment; null in a gap. */
export function positionAt(track: Track, t: number): Fix | null {
  const i = fixIndexAt(track.fixes, t);
  if (i < 0) return null;
  const segment = track.segments.find(([from, to]) => i >= from && i < to);
  if (!segment) return null;
  const a = track.fixes[i] as Fix;
  const b = i + 1 < segment[1] ? (track.fixes[i + 1] as Fix) : null;
  if (t === a.t) return a;
  if (!b) return null;
  const k = (t - a.t) / (b.t - a.t);
  const spd = a.spd !== null && b.spd !== null ? a.spd + (b.spd - a.spd) * k : null;
  // The short way round, as the map draws it and the server checks it.
  const lon = wrapLon(a.lon + lonDelta(a.lon, b.lon) * k);
  return { t, lat: a.lat + (b.lat - a.lat) * k, lon, spd };
}

/** The latest heart rate reading at or before `t` (within a minute), or null. */
export function heartRateAt(hr: HeartRate[], t: number): number | null {
  let lo = 0;
  let hi = hr.length - 1;
  let found = -1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if ((hr[mid] as HeartRate).t <= t) {
      found = mid;
      lo = mid + 1;
    } else hi = mid - 1;
  }
  const reading = hr[found];
  return reading && t - reading.t <= 60 ? reading.bpm : null;
}

/** The `q` quantile (0 … 1) of sorted values, nearest rank below; null for none. */
export function percentile(sorted: readonly number[], q: number): number | null {
  if (sorted.length === 0) return null;
  const index = Math.floor((sorted.length - 1) * Math.min(1, Math.max(0, q)));
  return sorted[index] ?? null;
}

/** The speeds (m/s) the color scale spans, slowest to fastest bin. */
export type SpeedRange = { low: number; high: number };

/**
 * The 5th to the 97th percentile of the fixes' speeds, so a session shows its full range
 * while one spike or a stop at the dock does not wash the colors out. Null without speeds.
 * The app uses the same approach (SessionReplayView's range and level).
 */
export function speedScaleRange(fixes: Fix[]): SpeedRange | null {
  const speeds = fixes.flatMap((f) => (f.spd === null ? [] : [f.spd])).sort((a, b) => a - b);
  const low = percentile(speeds, 0.05);
  const high = percentile(speeds, 0.97);
  return low === null || high === null ? null : { low, high };
}

/** Five steps, as the app's Theme.speedScale (components/session/colors.ts). */
export const SPEED_BINS = 5;

/**
 * The color bin (0 … SPEED_BINS - 1) for a speed, clamped at both ends. A session at one
 * steady speed (an empty range) sits in the middle bin, as in the app.
 */
export function speedBin(speed: number, range: SpeedRange): number {
  if (!(range.high > range.low)) return Math.floor(SPEED_BINS / 2);
  const fraction = (speed - range.low) / (range.high - range.low);
  return Math.min(SPEED_BINS - 1, Math.max(0, Math.floor(fraction * SPEED_BINS)));
}

type LineFeature = {
  type: "Feature";
  properties: { bin: number };
  geometry: { type: "LineString"; coordinates: [number, number][] };
};

/**
 * The track as LineStrings, each a run of consecutive fixes whose pair speeds fall in the
 * same color bin (0 … SPEED_BINS - 1, or -1 for unknown speed). Merging runs keeps the
 * feature count small for long sessions.
 */
export function speedLines(track: Track, range: SpeedRange | null) {
  const features: LineFeature[] = [];
  const binOf = (a: Fix, b: Fix) => {
    const speeds = [a.spd, b.spd].filter((s): s is number => s !== null);
    if (speeds.length === 0 || !range) return -1;
    return speedBin(speeds.reduce((sum, s) => sum + s, 0) / speeds.length, range);
  };
  for (const [from, to] of track.segments) {
    let current: LineFeature | null = null;
    for (let i = from + 1; i < to; i++) {
      const a = track.fixes[i - 1] as Fix;
      const b = track.fixes[i] as Fix;
      const bin = binOf(a, b);
      if (!current || current.properties.bin !== bin) {
        current = {
          type: "Feature",
          properties: { bin },
          geometry: { type: "LineString", coordinates: [[a.lon, a.lat]] },
        };
        features.push(current);
      }
      // Continue past ±180° instead of jumping back across the map: the line takes the
      // short way round, matching the server's crossing check.
      const coordinates = current.geometry.coordinates;
      const last = coordinates.at(-1) as [number, number];
      coordinates.push([last[0] + lonDelta(a.lon, b.lon), b.lat]);
    }
  }
  return { type: "FeatureCollection" as const, features };
}

/** [[minLon, minLat], [maxLon, maxLat]] over all fixes, or null without any. */
export function bounds(fixes: Fix[]): [[number, number], [number, number]] | null {
  if (fixes.length === 0) return null;
  let [minLon, minLat, maxLon, maxLat] = [180, 90, -180, -90];
  for (const f of fixes) {
    minLon = Math.min(minLon, f.lon);
    maxLon = Math.max(maxLon, f.lon);
    minLat = Math.min(minLat, f.lat);
    maxLat = Math.max(maxLat, f.lat);
  }
  return [
    [minLon, minLat],
    [maxLon, maxLat],
  ];
}

/** Evenly thins a series to at most `max` points for charts, keeping the last one. */
export function thin<T>(items: T[], max: number): T[] {
  if (items.length <= max) return items;
  const step = items.length / max;
  const out: T[] = [];
  for (let i = 0; i < max; i++) out.push(items[Math.floor(i * step)] as T);
  const last = items.at(-1);
  if (last !== undefined && out.at(-1) !== last) out.push(last);
  return out;
}

/** Samples the speed chart without joining across a route break or a missing speed. */
export function speedSeries(track: Track, max: number): { t: number; value: number | null }[] {
  const samples: { t: number; value: number; run: number }[] = [];
  let run = 0;
  for (const [from, to] of track.segments) {
    run++;
    for (let i = from; i < to; i++) {
      const fix = track.fixes[i] as Fix;
      if (fix.spd === null) run++;
      else samples.push({ t: fix.t, value: fix.spd, run });
    }
  }
  const points: { t: number; value: number | null }[] = [];
  let previous: (typeof samples)[number] | undefined;
  for (const sample of thin(samples, max)) {
    if (previous && previous.run !== sample.run) {
      points.push({ t: (previous.t + sample.t) / 2, value: null });
    }
    points.push({ t: sample.t, value: sample.value });
    previous = sample;
  }
  return points;
}

export const MANEUVER_TYPES = new Set(["tack", "gybe"]);

/** The server will not filter a track this large for anyone but its owner. */
export class TrackTooLargeError extends Error {}

/** Downloads and inflates a session's track. Null when it has none or it is withheld. */
export async function fetchTrack(
  fetcher: (path: string) => Promise<Response>,
  id: string,
): Promise<Track | null> {
  const response = await fetcher(`/sessions/${encodeURIComponent(id)}/track`);
  if (response.status === 404 || response.status === 403) return null;
  if (response.status === 422) throw new TrackTooLargeError();
  if (!response.ok || !response.body) throw new Error(`Track download failed: ${response.status}`);
  const text = await new Response(
    response.body.pipeThrough(new DecompressionStream("gzip")),
  ).text();
  return parseTrack(JSON.parse(text));
}

/** What the page shows: heart rate is the owner's alone (the API also withholds it). */
export const trackForViewer = (track: Track, isOwner: boolean): Track =>
  isOwner ? track : { ...track, hr: [] };
