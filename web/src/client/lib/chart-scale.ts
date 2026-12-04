// Axis ranges and tick labels for the session charts. The charts draw their lines with
// Recharts but put the tick labels in HTML (components/session/charts.tsx), so the labels
// keep their size on phones; these pure functions give both the same numbers.

import { MANEUVER_TYPES, type Track } from "./track";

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

/** A 1, 2, 2.5 or 5 × 10ⁿ step that splits `range` into at most `maxSteps` steps. */
export function niceStep(range: number, maxSteps: number): number {
  if (!(range > 0)) return 1;
  const raw = range / Math.max(1, maxSteps);
  const power = 10 ** Math.floor(Math.log10(raw));
  for (const m of [1, 2, 2.5, 5, 10]) {
    if (m * power >= raw - 1e-9) return m * power;
  }
  return 10 * power;
}

/** Multiples of the finest nice step that gives at most `maxTicks` ticks inside [low, high]. */
export function valueTicks(low: number, high: number, maxTicks = 5): number[] {
  let step = niceStep(high - low, maxTicks * 2);
  const inside = (s: number) => Math.floor(high / s + 1e-9) - Math.ceil(low / s - 1e-9) + 1;
  while (inside(step) > maxTicks) step = niceStep(step * 1.01, 1);
  const ticks: number[] = [];
  for (let v = Math.ceil(low / step - 1e-9) * step; v <= high + 1e-9; v += step) {
    ticks.push(Number(v.toFixed(6)));
  }
  return ticks;
}

/** Speed starts at 0 and ends on a nice tick at or above the fastest value. */
export function speedDomain(values: readonly (number | null)[]): [number, number] {
  const max = Math.max(0, ...values.filter((v): v is number => v !== null && Number.isFinite(v)));
  if (max <= 0) return [0, 1];
  const step = niceStep(max, 4);
  return [0, Math.ceil(max / step - 1e-9) * step];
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
