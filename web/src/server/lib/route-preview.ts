import {
  arcClearsZones,
  insideZone,
  lonDelta,
  MERCATOR_MAX_LAT,
  PRIVACY_GAP_EVENT,
  SHARED_TRACK_MAX_FIXES,
  shareTrack,
  type Zone,
} from "./session-privacy";

// Route previews (docs/formats.md, "Route preview v1"): a small, speed-binned outline of a
// session's track for list thumbnails, computed once by post-processing (lib/postprocess.ts)
// so the session list never reads a track. Pure functions over a parsed track v1 file.
//
// Privacy: a preview is built from the same projection others get (shareTrack), and is then
// checked again after simplification and rounding: no point inside a zone, and a break
// wherever the line between two kept points might pass through one (arcClearsZones). The
// owner's preview is the same with no zones.

/** Bump when the encoding, the binning or the meaning of a field changes. */
export const ROUTE_PREVIEW_VERSION = 1;
/** Most points in a preview, across all of its runs. */
export const PREVIEW_MAX_POINTS = 128;
/** A preview with enough fixes gets at least this many points, so speed colors show. */
export const PREVIEW_MIN_POINTS = 64;
/** Speed bins: `0` slowest … `4` fastest. */
export const PREVIEW_SPEED_BINS = 5;
/** The speed scale runs from this percentile of the Doppler speeds … */
export const PREVIEW_LOW_PERCENTILE = 0.05;
/** … to this one, so a few outliers do not wash the colors out. */
export const PREVIEW_HIGH_PERCENTILE = 0.97;
/** Bins character for a stretch with no Doppler speed. */
export const PREVIEW_UNKNOWN_BIN = "-";
/** Encoded polyline precision: 1e-5 degrees (about 1.1 m). */
const POLYLINE_FACTOR = 1e5;
/**
 * Without a replay projection, runs also break where fixes are more than this far apart in
 * time, as on the session map (client/lib/track.ts SEGMENT_GAP_S).
 */
export const PREVIEW_SEGMENT_GAP_S = 5;
/**
 * Speeds above this are not physical (WaterKit's GPS filter rejects Doppler speeds above
 * 50 m/s, and the API rejects such session speeds) and count as unknown.
 */
export const PREVIEW_MAX_SPEED_MPS = 50;
/** Douglas–Peucker stops below this share of the route's extent (and below 1 m). */
const TOLERANCE_SHARE = 0.001;
const METRES_PER_DEGREE = (6_371_008.8 * Math.PI) / 180;

export type RoutePreview = {
  v: typeof ROUTE_PREVIEW_VERSION;
  /** Google encoded polyline (precision 5) of every point, run after run. */
  polyline: string;
  /** One character per point: `0`–`4`, or `-` without a speed. */
  bins: string;
  /** Indices of points that start a new run: never draw a line from the point before. */
  breaks: number[];
  /** The speeds bin 0 starts at and bin 4 ends at (5th and 97th percentile), m/s. */
  speedLowMps: number | null;
  speedHighMps: number | null;
};

export type LatLon = { lat: number; lon: number };

// ---- Encoded polyline ------------------------------------------------------------------

function encodeSigned(value: number, out: string[]) {
  let v = value < 0 ? ~(value << 1) : value << 1;
  while (v >= 0x20) {
    out.push(String.fromCharCode((0x20 | (v & 0x1f)) + 63));
    v >>>= 5;
  }
  out.push(String.fromCharCode(v + 63));
}

/** The Google encoded polyline of points already rounded to 1e-5 degrees (integers ×1e5). */
export function encodePolyline(points: readonly { latE5: number; lonE5: number }[]): string {
  const out: string[] = [];
  let lat = 0;
  let lon = 0;
  for (const point of points) {
    encodeSigned(point.latE5 - lat, out);
    encodeSigned(point.lonE5 - lon, out);
    lat = point.latE5;
    lon = point.lonE5;
  }
  return out.join("");
}

/** Decodes a Google encoded polyline (precision 5). Throws on a malformed string. */
export function decodePolyline(encoded: string): LatLon[] {
  const points: LatLon[] = [];
  let index = 0;
  const next = () => {
    let result = 0;
    let shift = 0;
    for (;;) {
      if (index >= encoded.length) throw new Error("truncated polyline");
      const byte = encoded.charCodeAt(index++) - 63;
      if (byte < 0 || byte > 0x3f) throw new Error("invalid polyline character");
      result |= (byte & 0x1f) << shift;
      shift += 5;
      if (byte < 0x20) break;
    }
    return result & 1 ? ~(result >> 1) : result >> 1;
  };
  let lat = 0;
  let lon = 0;
  while (index < encoded.length) {
    lat += next();
    lon += next();
    points.push({ lat: lat / POLYLINE_FACTOR, lon: lon / POLYLINE_FACTOR });
  }
  return points;
}

/** A longitude as the polyline carries it: rounded to 1e-5 degrees. */
const quantize = (degrees: number) => Math.round(degrees * POLYLINE_FACTOR);

/**
 * A latitude as the polyline carries it: rounded to 1e-5 degrees, but never beyond Web
 * Mercator's limit (±85.0511°), where maps would clamp it to a position nobody checked.
 * A value that would round past the limit is rounded toward the equator instead.
 */
export function quantizeLat(degrees: number): number {
  const rounded = Math.round(degrees * POLYLINE_FACTOR);
  return Math.abs(rounded / POLYLINE_FACTOR) <= MERCATOR_MAX_LAT
    ? rounded
    : Math.trunc(degrees * POLYLINE_FACTOR);
}

// ---- Speed bins --------------------------------------------------------------------------

/** The 5th and 97th percentile of `speeds` (m/s), or null without any. */
export function speedRange(speeds: readonly number[]): { low: number; high: number } | null {
  if (speeds.length === 0) return null;
  const sorted = Float64Array.from(speeds).sort();
  const at = (q: number) => sorted[Math.floor((sorted.length - 1) * q)] as number;
  return { low: at(PREVIEW_LOW_PERCENTILE), high: at(PREVIEW_HIGH_PERCENTILE) };
}

/**
 * The bin (0–4) of `speed` on `range`, splitting it into five equal steps and clamping
 * outside it. A range with no width puts every speed in the middle bin. Null without a speed.
 */
export function speedBin(
  speed: number | null,
  range: { low: number; high: number } | null,
): number | null {
  if (speed === null || range === null) return null;
  if (!(range.high > range.low)) return Math.floor(PREVIEW_SPEED_BINS / 2);
  const step = Math.floor(((speed - range.low) / (range.high - range.low)) * PREVIEW_SPEED_BINS);
  return Math.min(PREVIEW_SPEED_BINS - 1, Math.max(0, step));
}

// ---- Simplification ----------------------------------------------------------------------

type Segment = { a: number; b: number; err: number; at: number };

/** The kept point's largest distance from the chord a–b, in the local metre frame. */
function segmentOf(x: Float64Array, y: Float64Array, a: number, b: number): Segment {
  const [ax, ay, bx, by] = [x[a] as number, y[a] as number, x[b] as number, y[b] as number];
  const [dx, dy] = [bx - ax, by - ay];
  const length2 = dx * dx + dy * dy;
  let err = -1;
  let at = -1;
  for (let i = a + 1; i < b; i++) {
    const [px, py] = [(x[i] as number) - ax, (y[i] as number) - ay];
    const k = length2 > 0 ? Math.min(1, Math.max(0, (px * dx + py * dy) / length2)) : 0;
    const d = Math.hypot(px - k * dx, py - k * dy);
    if (d > err) {
      err = d;
      at = i;
    }
  }
  return { a, b, err, at };
}

/**
 * Chooses which points of `runs` (index ranges [from, to) into x/y, metres) to keep:
 * every run's ends, then Douglas–Peucker's farthest point, largest error first across all
 * runs, until `maxPoints` or until the largest error is below the tolerance. Below
 * `minPoints`, the stretch with the most skipped points is split in the middle, so long
 * straight runs still get points to color. Runs of one point are dropped; when the ends of
 * all runs exceed `maxPoints`, the longest runs are kept. Returns the kept indices per run.
 */
export function simplifyRuns(
  x: Float64Array,
  y: Float64Array,
  runs: readonly [number, number][],
  maxPoints = PREVIEW_MAX_POINTS,
  minPoints = PREVIEW_MIN_POINTS,
): number[][] {
  let usable = runs.filter(([from, to]) => to - from >= 2);
  if (usable.length * 2 > maxPoints) {
    const lengthOf = ([from, to]: [number, number]) => {
      let sum = 0;
      for (let i = from + 1; i < to; i++) {
        sum += Math.hypot(
          (x[i] as number) - (x[i - 1] as number),
          (y[i] as number) - (y[i - 1] as number),
        );
      }
      return sum;
    };
    const longest = new Set(
      usable
        .map((run) => ({ run, length: lengthOf(run) }))
        .sort((p, q) => q.length - p.length)
        .slice(0, Math.floor(maxPoints / 2))
        .map((p) => p.run),
    );
    usable = usable.filter((run) => longest.has(run));
  }
  if (usable.length === 0) return [];

  let [minX, minY, maxX, maxY] = [Infinity, Infinity, -Infinity, -Infinity];
  for (const [from, to] of usable) {
    for (let i = from; i < to; i++) {
      minX = Math.min(minX, x[i] as number);
      maxX = Math.max(maxX, x[i] as number);
      minY = Math.min(minY, y[i] as number);
      maxY = Math.max(maxY, y[i] as number);
    }
  }
  const tolerance = Math.max(1, Math.hypot(maxX - minX, maxY - minY) * TOLERANCE_SHARE);

  const keep = new Set<number>();
  const segments: Segment[] = [];
  for (const [from, to] of usable) {
    keep.add(from);
    keep.add(to - 1);
    segments.push(segmentOf(x, y, from, to - 1));
  }
  let count = usable.length * 2;
  while (count < maxPoints) {
    let pick = -1;
    for (let s = 0; s < segments.length; s++) {
      const segment = segments[s] as Segment;
      if (segment.err > tolerance && (pick < 0 || segment.err > (segments[pick] as Segment).err)) {
        pick = s;
      }
    }
    let at = pick < 0 ? -1 : (segments[pick] as Segment).at;
    if (pick < 0 && count < minPoints) {
      let widest = 1;
      for (let s = 0; s < segments.length; s++) {
        const segment = segments[s] as Segment;
        if (segment.b - segment.a > widest) {
          widest = segment.b - segment.a;
          pick = s;
        }
      }
      if (pick >= 0) {
        const segment = segments[pick] as Segment;
        at = Math.floor((segment.a + segment.b) / 2);
      }
    }
    if (pick < 0) break;
    const { a, b } = segments[pick] as Segment;
    keep.add(at);
    count += 1;
    segments[pick] = segmentOf(x, y, a, at);
    segments.push(segmentOf(x, y, at, b));
  }
  return usable.map(([from, to]) => {
    const kept: number[] = [];
    for (let i = from; i < to; i++) if (keep.has(i)) kept.push(i);
    return kept;
  });
}

// ---- Preview -----------------------------------------------------------------------------

const finite = (value: unknown): value is number =>
  typeof value === "number" && Number.isFinite(value);

/**
 * The route preview of `track` as a viewer with these `zones` may see it: pass the owner's
 * zones for everyone else, none for the owner. Null when the track has no line to draw
 * (fewer than two visible fixes in a run). Throws TrackTooLarge above `maxFixes`.
 */
export function routePreview(
  track: unknown,
  zones: readonly Zone[],
  maxFixes = SHARED_TRACK_MAX_FIXES,
): RoutePreview | null {
  const shared = shareTrack(track, zones, null, maxFixes);
  if (!shared) return null;
  const gps = shared.gps as Record<string, unknown[]>;
  const lat = gps.lat as number[];
  const lon = gps.lon as number[];
  const n = lat.length;
  if (n < 2) return null;
  // As the session map reads it (client/lib/track.ts): replay speeds when a projection exists.
  const replaySegment = Array.isArray(gps.replaySegment) ? gps.replaySegment : null;
  const rawSpeed = (replaySegment ? gps.replaySpd : gps.spd) ?? [];
  const speed = Array.from({ length: n }, (_, i) => {
    const s = rawSpeed[i];
    return finite(s) && s >= 0 && s <= PREVIEW_MAX_SPEED_MPS ? s : null;
  });
  const runs = previewRuns(
    gps.t as number[],
    replaySegment,
    shared.events as { t: number; type: string; data?: { index?: unknown } }[],
  );

  // A local metre frame around the first fix, taking longitude the short way round.
  const [lat0, lon0] = [lat[0] as number, lon[0] as number];
  const cos0 = Math.cos((lat0 * Math.PI) / 180);
  const x = new Float64Array(n);
  const y = new Float64Array(n);
  for (let i = 0; i < n; i++) {
    x[i] = lonDelta(lon0, lon[i] as number) * cos0 * METRES_PER_DEGREE;
    y[i] = ((lat[i] as number) - lat0) * METRES_PER_DEGREE;
  }
  const range = speedRange(speed.filter((s): s is number => s !== null));

  // Each kept point's bin covers the fixes after the previous kept point, up to itself.
  type Point = { latE5: number; lonE5: number; bin: number | null; startsRun: boolean };
  const candidates: Point[] = [];
  for (const kept of simplifyRuns(x, y, runs)) {
    let previous = -1;
    for (const i of kept) {
      let [sum, count] = [0, 0];
      for (let j = previous < 0 ? i : previous + 1; j <= i; j++) {
        const s = speed[j];
        if (s != null) {
          sum += s;
          count += 1;
        }
      }
      candidates.push({
        latE5: quantizeLat(lat[i] as number),
        lonE5: quantize(lon[i] as number),
        bin: speedBin(count > 0 ? sum / count : null, range),
        startsRun: previous < 0,
      });
      previous = i;
    }
  }

  // Check the rounded, simplified line again: no point inside a zone, and a break wherever
  // the line between two kept points might pass through one.
  const points: Point[] = [];
  let hidden = false;
  for (const point of candidates) {
    const at = { lat: point.latE5 / POLYLINE_FACTOR, lon: point.lonE5 / POLYLINE_FACTOR };
    if (zones.length > 0 && insideZone(at, zones)) {
      hidden = true;
      continue;
    }
    const before = points.at(-1);
    const startsRun =
      !before ||
      point.startsRun ||
      hidden ||
      (zones.length > 0 &&
        !arcClearsZones(
          { lat: before.latE5 / POLYLINE_FACTOR, lon: before.lonE5 / POLYLINE_FACTOR },
          at,
          zones,
        ));
    points.push({ ...point, startsRun });
    hidden = false;
  }
  // A run of one point draws nothing.
  const drawn = points.filter(
    (point, i) => !(point.startsRun && (i + 1 === points.length || points[i + 1]?.startsRun)),
  );
  if (drawn.length < 2) return null;

  const breaks: number[] = [];
  drawn.forEach((point, i) => {
    if (i > 0 && point.startsRun) breaks.push(i);
  });
  const round = (mps: number) => Math.round(mps * 100) / 100;
  return {
    v: ROUTE_PREVIEW_VERSION,
    polyline: encodePolyline(drawn),
    bins: drawn.map((p) => (p.bin === null ? PREVIEW_UNKNOWN_BIN : String(p.bin))).join(""),
    breaks,
    speedLowMps: range ? round(range.low) : null,
    speedHighMps: range ? round(range.high) : null,
  };
}

/**
 * Index ranges [from, to) of the runs the session map draws (client/lib/track.ts
 * parseTrack and segmentsOf), over a shared track's sorted columns: a run breaks at every
 * privacy gap (by index); with a replay projection, where the replay segment changes;
 * without one, at time gaps over PREVIEW_SEGMENT_GAP_S and at the first fix after a resume
 * that follows a pause.
 */
export function previewRuns(
  t: readonly number[],
  replaySegment: readonly unknown[] | null,
  events: readonly { t: number; type: string; data?: { index?: unknown } }[],
): [number, number][] {
  const breakBefore = new Set<number>();
  const resumes: number[] = [];
  let paused = false;
  for (const event of events) {
    const index = event.data?.index;
    if (event.type === PRIVACY_GAP_EVENT && Number.isSafeInteger(index)) {
      breakBefore.add(index as number);
    } else if (event.type === "pause") paused = true;
    else if (event.type === "resume" && paused) {
      paused = false;
      resumes.push(event.t);
    }
  }
  const runs: [number, number][] = [];
  let from = 0;
  let nextResume = 0;
  for (let i = 1; i <= t.length; i++) {
    let split = i === t.length || breakBefore.has(i);
    if (i < t.length) {
      const [before, now] = [t[i - 1] as number, t[i] as number];
      if (replaySegment) {
        if (replaySegment[i] !== replaySegment[i - 1]) split = true;
      } else {
        if (now - before > PREVIEW_SEGMENT_GAP_S) split = true;
        while (nextResume < resumes.length && (resumes[nextResume] as number) <= now) {
          if ((resumes[nextResume] as number) > before) split = true;
          nextResume++;
        }
      }
    }
    if (split) {
      runs.push([from, i]);
      from = i;
    }
  }
  return runs;
}

/** Both previews of a track: the owner's (no zones) and everyone else's (zones cut). */
export function routePreviews(
  track: unknown,
  zones: readonly Zone[],
): { owner: RoutePreview | null; shared: RoutePreview | null } {
  const owner = routePreview(track, []);
  return { owner, shared: zones.length === 0 ? owner : routePreview(track, zones) };
}
