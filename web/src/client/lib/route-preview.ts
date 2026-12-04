// Route preview v1 (docs/formats.md): the optional, speed-binned outline on session list items
// that route-card thumbnails draw as SVG. Servers without previews leave it out, so every
// field is checked here and anything unexpected falls back to the plain thumbnail.

import { lonDelta, SPEED_BINS } from "./track";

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

/**
 * Reads a list item's `preview`. Null when it is missing, of a version this page doesn't
 * know, malformed, or has fewer than two points: the card then shows the plain thumbnail.
 */
export function parseRoutePreview(raw: unknown): DecodedPreview | null {
  if (typeof raw !== "object" || raw === null) return null;
  const preview = raw as Partial<Record<keyof RoutePreview, unknown>>;
  if (preview.v !== 1 || typeof preview.polyline !== "string") return null;
  const points = decodePolyline(preview.polyline);
  if (!points || points.length < 2) return null;
  if (points.some(([lat, lon]) => Math.abs(lat) > 90 || Math.abs(lon) > 180)) return null;
  const binText = typeof preview.bins === "string" ? preview.bins : "";
  const bins = points.map((_, i) => {
    const bin = Number.parseInt(binText[i] ?? "", 10);
    return Number.isInteger(bin) && bin >= 0 && bin < SPEED_BINS ? bin : null;
  });
  const breaks = new Set<number>();
  if (Array.isArray(preview.breaks)) {
    for (const index of preview.breaks) {
      if (Number.isInteger(index) && index > 0 && index < points.length) breaks.add(index);
    }
  }
  return { points, bins, breaks };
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
  const [minX, maxX] = [Math.min(...xs), Math.max(...xs)];
  const [minY, maxY] = [Math.min(...ys), Math.max(...ys)];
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
