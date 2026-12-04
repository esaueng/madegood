// Route preview v1 (docs/formats.md): the optional, speed-binned outline on session list items
// that route-card thumbnails draw as SVG. Servers without previews leave it out, so every
// field is checked here and anything unexpected falls back to the plain thumbnail.

import { lonDelta } from "./track";

/** The preview as the API sends it. Optional on list items; read it with parseRoutePreview. */
export type RoutePreview = {
  v: 1;
  /** Google encoded polyline, precision 5, latitude then longitude, every point in time order. */
  polyline: string;
  /** One character per point: "0"–"4" is the bin of the stretch into it, "-" unknown. */
  bins: string;
  /** Ascending indices of points that start a new run (never 0). */
  breaks: number[];
  speedLowMps: number | null;
  speedHighMps: number | null;
};

/** A decoded preview: points as [lat, lon], a bin (or null) per point, and run starts. */
export type DecodedPreview = {
  points: [number, number][];
  bins: (number | null)[];
  breaks: Set<number>;
};

/**
 * Decodes a Google encoded polyline at precision 5 into [lat, lon] pairs. Returns null for
 * text that is not a whole polyline (a character out of range, or a value cut short).
 */
export function decodePolyline(text: string): [number, number][] | null {
  const values: number[] = [];
  let result = 0;
  let shift = 0;
  for (let i = 0; i < text.length; i++) {
    const byte = text.charCodeAt(i) - 63;
    if (byte < 0 || byte > 63 || shift > 30) return null;
    result |= (byte & 0x1f) << shift;
    shift += 5;
    if (byte < 0x20) {
      values.push(result & 1 ? ~(result >> 1) : result >> 1);
      result = 0;
      shift = 0;
    }
  }
  if (shift !== 0 || values.length % 2 !== 0) return null;
  const points: [number, number][] = [];
  let lat = 0;
  let lon = 0;
  for (let i = 0; i < values.length; i += 2) {
    lat += values[i] as number;
    lon += values[i + 1] as number;
    points.push([lat / 1e5, lon / 1e5]);
  }
  return points;
}

/** Route preview v1 holds at most this many points (docs/formats.md). */
export const MAX_PREVIEW_POINTS = 128;

/**
 * Longest polyline text worth decoding: each coordinate delta takes at most 6 characters
 * at precision 5 (a ±180° jump), two per point. Anything longer can't be a v1 preview.
 */
const MAX_POLYLINE_LENGTH = MAX_PREVIEW_POINTS * 2 * 6;

/**
 * Reads a list item's `preview`. Null, so the card shows the plain thumbnail, when it is
 * missing, of a version this page doesn't know, or breaks v1's rules: more than 128 points
 * (or fewer than two), a coordinate out of range, a `bins` string whose length differs from
 * the point count or holds anything but 0–4 and "-", or `breaks` that aren't ascending
 * indices inside the route. Never throws.
 */
export function parseRoutePreview(raw: unknown): DecodedPreview | null {
  try {
    return parseStrict(raw);
  } catch {
    return null;
  }
}

function parseStrict(raw: unknown): DecodedPreview | null {
  if (typeof raw !== "object" || raw === null) return null;
  const preview = raw as Partial<Record<keyof RoutePreview, unknown>>;
  if (preview.v !== 1) return null;
  const { polyline, bins: binText, breaks: breakList } = preview;
  if (typeof polyline !== "string" || polyline.length > MAX_POLYLINE_LENGTH) return null;
  const points = decodePolyline(polyline);
  if (!points || points.length < 2 || points.length > MAX_PREVIEW_POINTS) return null;
  if (points.some(([lat, lon]) => Math.abs(lat) > 90 || Math.abs(lon) > 180)) return null;
  if (typeof binText !== "string" || binText.length !== points.length) return null;
  if (!/^[0-4-]*$/.test(binText)) return null;
  const bins = [...binText].map((c) => (c === "-" ? null : Number(c)));
  if (!Array.isArray(breakList)) return null;
  const breaks = new Set<number>();
  let previous = 0;
  for (const index of breakList) {
    if (!Number.isInteger(index) || index <= previous || index >= points.length) return null;
    breaks.add(index);
    previous = index;
  }
  return { points, bins, breaks };
}

function extent(values: readonly number[]): [number, number] {
  let min = Infinity;
  let max = -Infinity;
  for (const value of values) {
    if (value < min) min = value;
    if (value > max) max = value;
  }
  return [min, max];
}

/** One stroke of the thumbnail: consecutive stretches in one bin (null: unknown speed). */
export type PreviewStroke = { bin: number | null; points: string };

/**
 * Projects a preview into a `width` × `height` box with `pad` px of margin, keeping its
 * proportions (an equirectangular projection scaled by the cosine of the mean latitude) and
 * centering it. Longitudes are unwrapped the short way across ±180°, so a route over the
 * antimeridian stays in one piece. No stroke crosses a break.
 */
export function previewStrokes(
  preview: DecodedPreview,
  width: number,
  height: number,
  pad: number,
): PreviewStroke[] {
  const { points, bins, breaks } = preview;
  const lons: number[] = [];
  for (let i = 0; i < points.length; i++) {
    const [, lon] = points[i] as [number, number];
    lons.push(i === 0 ? lon : (lons[i - 1] as number) + lonDelta(points[i - 1]?.[1] ?? lon, lon));
  }
  const meanLat = points.reduce((sum, [lat]) => sum + lat, 0) / points.length;
  const kx = Math.max(0.01, Math.cos((meanLat * Math.PI) / 180));
  const xs = lons.map((lon) => lon * kx);
  const ys = points.map(([lat]) => -lat);
  // Loops, not Math.min(...xs): spreading a long array overflows the call stack.
  const [minX, maxX] = extent(xs);
  const [minY, maxY] = extent(ys);
  const spanX = maxX - minX;
  const spanY = maxY - minY;
  const innerW = Math.max(0, width - 2 * pad);
  const innerH = Math.max(0, height - 2 * pad);
  const scale =
    spanX > 0 || spanY > 0
      ? Math.min(spanX > 0 ? innerW / spanX : Infinity, spanY > 0 ? innerH / spanY : Infinity)
      : 0;
  const offsetX = (width - spanX * scale) / 2;
  const offsetY = (height - spanY * scale) / 2;
  const round = (n: number) => Math.round(n * 10) / 10;
  const at = (i: number) =>
    `${round(offsetX + ((xs[i] as number) - minX) * scale)},${round(offsetY + ((ys[i] as number) - minY) * scale)}`;

  const strokes: { bin: number | null; points: string[] }[] = [];
  let current: (typeof strokes)[number] | null = null;
  for (let i = 1; i < points.length; i++) {
    if (breaks.has(i)) {
      current = null;
      continue;
    }
    const bin = bins[i] ?? null;
    if (!current || current.bin !== bin) {
      current = { bin, points: [at(i - 1)] };
      strokes.push(current);
    }
    current.points.push(at(i));
  }
  return strokes.map((stroke) => ({ bin: stroke.bin, points: stroke.points.join(" ") }));
}
