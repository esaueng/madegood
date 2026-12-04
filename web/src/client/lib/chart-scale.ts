// Axis ranges and tick labels for the session charts. The charts draw their lines with
// Recharts but put the tick labels in HTML (components/session/charts.tsx), so the labels
// keep their size on phones; these pure functions give both the same numbers.

import { type Fix, MANEUVER_TYPES, type Track } from "./track";

/** A chart's plot height, px. */
export const CHART_PLOT_HEIGHT = 150;
/**
 * A whole chart (caption, plot and the time labels under it), px. Kept here, not in the
 * lazily loaded charts module, so the page's placeholders reserve the same height.
 */
export const CHART_BLOCK_HEIGHT = 216;

/** A Recharts-style domain bound: a number, or "dataMin"/"dataMax" with an optional offset. */
export type DomainBound = number | `${"dataMin" | "dataMax"}${"" | ` ${"+" | "-"} ${number}`}`;

/** Heart rate fits its data, so the curve isn't flattened against an axis that starts at 0. */
export const HEART_RATE_DOMAIN = ["dataMin - 10", "dataMax + 5"] as const satisfies readonly [
  DomainBound,
  DomainBound,
];

function resolveBound(bound: DomainBound, min: number, max: number): number {
  if (typeof bound === "number") return bound;
  const match = /^(dataMin|dataMax)(?: ([+-]) (\d+(?:\.\d+)?))?$/.exec(bound);
  if (!match) throw new Error(`Unsupported domain bound: ${bound}`);
  const base = match[1] === "dataMin" ? min : max;
  const offset = match[3] === undefined ? 0 : Number(match[3]);
  return match[2] === "-" ? base - offset : base + offset;
}

/** The numeric [low, high] a domain gives for these values; null without finite values. */
export function resolveDomain(
  domain: readonly [DomainBound, DomainBound],
  values: readonly (number | null)[],
): [number, number] | null {
  let min = Number.POSITIVE_INFINITY;
  let max = Number.NEGATIVE_INFINITY;
  for (const v of values) {
    if (v === null || !Number.isFinite(v)) continue;
    min = Math.min(min, v);
    max = Math.max(max, v);
  }
  if (min > max) return null;
  const low = resolveBound(domain[0], min, max);
  const high = resolveBound(domain[1], min, max);
  // A flat series still needs a range to draw in.
  return high > low ? [low, high] : [low - 1, low + 1];
}

const MULTIPLIERS = [1, 2, 2.5, 5] as const;
/** The largest finite nice step (5 × 10³⁰⁷); steps never grow past it. */
const MAX_STEP = 5e307;

/**
 * A 1, 2, 2.5 or 5 × 10ⁿ step that splits `range` into at most `maxSteps` steps. The
 * comparison is relative, so it works the same for a range of 1e-12 as of 1e12.
 */
export function niceStep(range: number, maxSteps: number): number {
  if (!(range > 0) || !Number.isFinite(range)) return 1;
  const raw = range / Math.max(1, maxSteps);
  const exponent = Math.floor(Math.log10(raw));
  for (const e of [exponent, exponent + 1]) {
    for (const m of MULTIPLIERS) {
      const step = m * 10 ** e;
      if (step >= raw * (1 - 1e-9)) return Math.min(step, MAX_STEP);
    }
  }
  return MAX_STEP;
}

/** The next nice step strictly above `step` (2 after 1, 2.5 after 2, 10 after 5). */
export function nextNiceStep(step: number): number {
  if (!(step > 0) || !Number.isFinite(step)) return 1;
  const exponent = Math.floor(Math.log10(step));
  for (const e of [exponent, exponent + 1]) {
    for (const m of MULTIPLIERS) {
      const next = m * 10 ** e;
      if (next > step * (1 + 1e-9)) return Math.min(next, MAX_STEP);
    }
  }
  return MAX_STEP;
}

/**
 * Multiples of the finest nice step that gives at most `maxTicks` ticks inside [low, high].
 * Steps grow strictly (each at least 1.25 × the last), and both loops are capped, so it
 * always ends.
 */
export function valueTicks(low: number, high: number, maxTicks = 5): number[] {
  if (!Number.isFinite(low) || !Number.isFinite(high) || !(high > low)) {
    return Number.isFinite(low) ? [low] : [];
  }
  const inside = (s: number) => Math.floor(high / s + 1e-9) - Math.ceil(low / s - 1e-9) + 1;
  let step = niceStep(high - low, maxTicks * 2);
  for (let i = 0; i < 64 && step < MAX_STEP && inside(step) > maxTicks; i++) {
    step = nextNiceStep(step);
  }
  const ticks: number[] = [];
  const first = Math.ceil(low / step - 1e-9);
  for (let k = 0; k < maxTicks; k++) {
    const v = (first + k) * step;
    if (!(v <= high + step * 1e-9) || !Number.isFinite(v)) break;
    ticks.push(Number(v.toPrecision(12)));
  }
  return ticks;
}

/**
 * The speed axis's top, in display units: at least MIN_SPEED_AXIS, so a near-still track
 * (a mooring, a drifting buoy) still draws on a readable axis.
 */
export const MIN_SPEED_AXIS = 1;

/** Speed starts at 0 and ends on a nice tick at or above the fastest value. */
export function speedDomain(values: readonly (number | null)[]): [number, number] {
  let max = MIN_SPEED_AXIS;
  for (const v of values) {
    if (v !== null && Number.isFinite(v) && v > max) max = v;
  }
  const step = niceStep(max, 4);
  const top = Math.ceil(max / step - 1e-9) * step;
  return [0, Number.isFinite(top) && top >= max ? top : max];
}

/** "7.5", "10", "142.5": as many decimals as the step needs. */
export function tickLabel(value: number, ticks: readonly number[]): string {
  const decimals = ticks.some((t) => Math.abs(t - Math.round(t)) > 1e-6)
    ? ticks.some((t) => Math.abs(t * 10 - Math.round(t * 10)) > 1e-6)
      ? 2
      : 1
    : 0;
  return value.toFixed(decimals).replace(/\.0+$|(\.\d*?)0+$/, "$1");
}

const MINUTE_STEPS = [1, 2, 5, 10, 15, 20, 30, 60];
const HOUR_STEPS = [1, 2, 3, 6, 12, 24];

/**
 * Time-axis ticks from 0 to `endT` seconds: in minutes up to three hours, then in hours, with
 * at most `maxTicks` labels. A tick in the last 8 % is left out so its label can't run into
 * the unit at the axis end.
 */
export function timeTicks(
  endT: number,
  maxTicks = 6,
): { unit: "min" | "h"; ticks: { t: number; label: string }[] } {
  const hours = endT > 3 * 3600;
  const unitS = hours ? 3600 : 60;
  const span = endT / unitS;
  const steps = hours ? HOUR_STEPS : MINUTE_STEPS;
  const step =
    steps.find((s) => span / s <= maxTicks - 1) ??
    (steps.at(-1) as number) * Math.ceil(span / ((maxTicks - 1) * (steps.at(-1) as number)));
  const ticks: { t: number; label: string }[] = [];
  for (let v = 0; v * unitS <= endT * 0.92 || v === 0; v += step) {
    ticks.push({ t: v * unitS, label: String(v) });
  }
  return { unit: hours ? "h" : "min", ticks };
}

/** Where `value` sits along [low, high], 0 … 1 (clamped). */
export const fraction = (value: number, low: number, high: number) =>
  high > low ? Math.min(1, Math.max(0, (value - low) / (high - low))) : 0;

/** The heart-rate chart's numeric range: HEART_RATE_DOMAIN applied to the readings. */
export const heartRateRange = (bpm: readonly number[]) => resolveDomain(HEART_RATE_DOMAIN, bpm);

/** Times of the track's tacks and gybes, for the speed chart's ticks. */
export const maneuverTimes = (track: Pick<Track, "events">) =>
  track.events.filter((e) => MANEUVER_TYPES.has(e.type)).map((e) => e.t);

/**
 * Which charts a track draws: speed needs at least one fix with a Doppler speed inside a
 * segment (what speedSeries plots), heart rate at least two readings. The page sizes its
 * placeholders from this, so it reserves room only for charts that will appear.
 */
export function chartsFor(track: Pick<Track, "fixes" | "segments" | "hr">): {
  speed: boolean;
  heartRate: boolean;
} {
  const speed = track.segments.some(([from, to]) => {
    for (let i = from; i < to; i++)
      if ((track.fixes[i] as Fix | undefined)?.spd != null) return true;
    return false;
  });
  return { speed, heartRate: track.hr.length > 1 };
}
